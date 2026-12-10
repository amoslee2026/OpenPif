// tb_openpif_lqidx.sv —— TIMING 档 LQ 索引分配（F1 平移，I-LQ-RSV-400）集成 TB
//
// 合并说明（t/lqrsv merge main）：本文件两侧同名新增（无 merge-base）。两侧都是
// 同一测试的不同迭代 —— main 侧按「候选窗口 `openpif_lq_win`」写，本侧按「程序序
// FIFO `openpif_lq_fifo`」写。裁决为取**超集**并以 FIFO 版为基础：
//   · main T1（派发 load 的索引 ∈ avail 且组内不重复）= 本侧 T1，逐条相同，保留；
//   · main T2（窗口内容 == avail 升序前缀、cnt == min(|avail|,WIN)）是窗口实现的
//     白盒判据；LQ 侧已换 FIFO（窗口退场），其对应判据由本侧 T2（FIFO 队头/cnt
//     与参考队列模型逐拍相同）+ T3（模型集合 == avail）覆盖，且强于前者
//     （集合相等 ⇒ 条数相等，且不再假设"索引顺序 = 升序前缀"）；
//   · main 无 flush / 入队溢出 / 释放路径的用例，本侧全部保留。
// 因此本文件是两侧用例的并集；仅去掉 main 已删除的 `sq_head_slot_o`/
// `sq_head_drop_o` 端口连接（ftqhead 之后 SQ pop 只由 store 条数与队头标志决定）。
//
// 目标（三条判据）：
//   T1 每条被宣布派发的 load，其 `lq_idx` 必须在当拍 `avail = free & ~rsv` 里，
//      且组内不重复（对体系结构可见的安全判据）。
//   T2 `openpif_lq_fifo` 的队头窗口（slot 0..5 + cnt）与参考队列模型逐拍相同
//      （参考模型与 rename_top 的接线口径一致：上升沿入队、消费前缀出队、
//       flush/溢出整表重建）。
//   T3 参考队列的**集合**逐拍等于 `avail` ⇒ 「LQ 可分配给 load 的索引集合」与
//      旧位图实现完全相同（旧实现取 avail 的第 k 个置位；本结构取队头第 k 个可用槽，
//      集合相同、每拍可分配条数相同）。
//
// 与 rename_top 的接线一一对应（复制这四条组合式，避免 TB 与 RTL 口径漂移）：
//   push_mask = free_nxt & ~free_cur        （`lq_free_vec_i` 上升沿）
//   rebuild   = flush | popcount(push_mask) > PUSHW
//   pop_n     = max(被消费槽号)+1，否则队首连续不可用槽数
//   rebuild_free = free_nxt & ~rsv_nxt
`timescale 1ns/1ps
module tb_openpif_lqidx;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
  import openpif_issue_pkg::*;

  localparam int LQ_ENT = LQ_ENTRIES;   // 128
  localparam int SQ_ENT = SQ_ENTRIES;   // 96
  localparam int PW     = CORE_WIDTH;
  localparam int PSHW   = CORE_WIDTH + 2;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  // ---- 状态（TB 侧 = LQ 物理空闲位图 / rename 预留位图）------------------
  logic [LQ_ENT-1:0] free_v, free_pre_q, rsv_v;
  logic [LQ_ENT-1:0] rsv_nxt;
  logic              flush, flush_d;

  // ---- dispatch 端口 ----------------------------------------------------
  logic [CORE_WIDTH-1:0]           dec_valid;
  uop_t [CORE_WIDTH-1:0]           dec_uop;
  uop_t [CORE_WIDTH-1:0]           ren_uop;
  logic [CORE_WIDTH-1:0][2:0][8:0] ren_old_preg;
  logic [CORE_WIDTH-1:0][2:0]      ren_dst_is_fp;
  logic [CORE_WIDTH-1:0][1:0]      ren_br_id;
  logic [8:0]           rob_free;
  logic [7:0]           rob_tail;
  // DUT 的 `rob_tail_plus_i`：每 lane 分配 tag = tail + lane（原先由 DUT 内部算）
  logic [CORE_WIDTH-1:0][7:0] rob_tail_plus;
  always_comb for (int l = 0; l < CORE_WIDTH; l++) rob_tail_plus[l] = rob_tail + 8'(l);
  logic [3:0][6:0]      iq_free;
  logic [6:0]           iq_mem_free;
  logic [7:0]           lq_free, sq_free;
  logic [SQ_ENT-1:0]    sq_free_vec, sq_rsv_vec;

  logic [CORE_WIDTH-1:0]           disp_valid;
  rob_word_t [CORE_WIDTH-1:0]      rob_entry;
  uop_t [CORE_WIDTH-1:0]           iq_uop;
  logic [CORE_WIDTH-1:0]           iq_valid;
  logic [CORE_WIDTH-1:0]           lsu_load, lsu_store;
  logic [CORE_WIDTH-1:0][6:0]      sq_idx, lq_idx;
  logic [CORE_WIDTH-1:0][6:0]      sq_fifo_head, lq_fifo_head;
  logic [7:0]                      sq_fifo_cnt, lq_fifo_cnt;
  logic [CORE_WIDTH-1:0][2:0]      lq_head_slot;
  logic [2:0]                      lq_head_drop;
  logic [2:0]           plan_num;

  // FIFO 入队/出队（由本 TB 按 rename_top 的口径组合）
  logic [PSHW-1:0]          lq_push_vld;
  logic [PSHW-1:0][6:0]     lq_push_idx;

  openpif_dispatch #(.R6_REG_CREDIT(1'b0)) u_dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .dec_valid_i (dec_valid), .dec_uop_i (dec_uop),
      .ren_uop_i (ren_uop), .ren_old_preg_i (ren_old_preg),
      .ren_dst_is_fp_i (ren_dst_is_fp), .ren_br_id_i (ren_br_id),
      .rob_free_i (rob_free), .rob_tail_plus_i (rob_tail_plus),
      .tag_block_i ('0),
      .iq_free_i (iq_free), .iq_mem_free_i (iq_mem_free),
      .lq_free_i (lq_free), .sq_free_i (sq_free),
      .sq_free_vec_i (sq_free_vec), .lq_free_vec_i (free_v),
      .sq_rsv_vec_i (sq_rsv_vec), .lq_rsv_vec_i (rsv_v),
      .disp_valid_o (disp_valid), .rob_entry_o (rob_entry),
      .iq_uop_o (iq_uop), .iq_valid_o (iq_valid),
      .lsu_load_o (lsu_load), .lsu_store_o (lsu_store),
      .sq_idx_o (sq_idx), .lq_idx_o (lq_idx),
      .sq_fifo_head_i (sq_fifo_head), .sq_fifo_cnt_i (sq_fifo_cnt),
      .lq_fifo_head_i (lq_fifo_head), .lq_fifo_cnt_i (lq_fifo_cnt),
      .lq_head_slot_o (lq_head_slot), .lq_head_drop_o (lq_head_drop),
      .plan_num_o (plan_num)
  );

  // ---- pop / push / rebuild（= rename_top 的组合式）---------------------
  logic [2:0]  lq_pop_n;
  logic        lq_rebuild, lq_push_ovf;
  logic [LQ_ENT-1:0] lq_push_mask, lq_rebuild_free;

  logic disp_fire_or;   // 本 TB 恒 accept
  always_comb begin
    automatic logic [2:0] n = 3'd0;
    // 复位期 dispatch 输出无意义：真实设计里 disp_fire 被 accept/rst 门控，这里同样门控
    if (rst_n)
      for (int l = 0; l < CORE_WIDTH; l++)
        if (disp_valid[l] && ren_uop[l].is_load && (3'(lq_head_slot[l]) >= n))
          n = 3'(lq_head_slot[l] + 3'd1);
    lq_pop_n = (n == 3'd0) ? (rst_n ? lq_head_drop : 3'd0) : n;
  end

  openpif_lq_fifo #(
      .ENTRIES (LQ_ENT), .AW (LQ_W), .POPW (PW), .PUSHW (PSHW)
  ) u_lq_fifo (
      .clk_i (clk), .rst_n_i (rst_n),
      .push_vld_i (lq_push_vld), .push_idx_i (lq_push_idx),
      .pop_n_i (lq_pop_n), .head_idx_o (lq_fifo_head),
      .rebuild_i (lq_rebuild), .rebuild_free_i (lq_rebuild_free),
      .cnt_o (lq_fifo_cnt)
  );

  // 下一拍状态（本拍沿写入）
  logic [LQ_ENT-1:0] free_nxt, rsv_land, rsv_flushd, rel_set;
  logic [3:0]        push_cnt4;
  always_comb begin
    free_nxt = (free_v | rel_set) & ~rsv_land;
    // 预留：本拍派发的 load 索引（rename_top 的 lq_rsv_set）；落地/冲刷清除
    rsv_nxt  = (rsv_v | ({LQ_ENT{1'b0}})) ;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (disp_valid[l] && ren_uop[l].is_load)
        rsv_nxt[int'(lq_idx[l])] = 1'b1;
    rsv_nxt = (rsv_nxt & ~rsv_land & ~rsv_flushd);
    lq_push_mask  = free_nxt & ~free_v;
    lq_rebuild_free = free_nxt & ~rsv_nxt;
    push_cnt4 = 4'd0;
    for (int i = 0; i < LQ_ENT; i++)
      push_cnt4 = (push_cnt4 == 4'd15) ? push_cnt4 : 4'(push_cnt4 + 4'(lq_push_mask[i]));
    lq_push_ovf = (push_cnt4 > 4'(PSHW));
    lq_rebuild  = flush | flush_d | lq_push_ovf | (lq_head_drop != 3'd0);
    begin : pack
      automatic int pk = 0;
      lq_push_vld = '0;
      lq_push_idx = '0;
      for (int i = 0; i < LQ_ENT; i++)
        if (lq_push_mask[i] && (pk < PSHW)) begin
          lq_push_vld[pk] = 1'b1;
          lq_push_idx[pk] = LQ_W'(i);
          pk++;
        end
    end
  end

  // ---- 参考队列模型 ------------------------------------------------------
  int ref_q[LQ_ENT];
  int ref_head = 0, ref_cnt = 0;
  function automatic int ref_at(input int k); return ref_q[(ref_head + k) % LQ_ENT]; endfunction
  function automatic void ref_rebuild(input logic [LQ_ENT-1:0] m);
    ref_cnt = 0; ref_head = 0;
    for (int i = 0; i < LQ_ENT; i++) if (m[i]) begin ref_q[ref_cnt] = i; ref_cnt++; end
  endfunction
  function automatic void ref_step(input logic [PSHW-1:0] pv,
                                   input logic [PSHW-1:0][6:0] pi, input int pn);
    automatic int pe = (pn > ref_cnt) ? ref_cnt : pn;
    ref_head = (ref_head + pe) % LQ_ENT;
    ref_cnt -= pe;
    begin : do_push
      automatic int pk = 0, fit;
      automatic int psh = 0;
      for (int k = 0; k < PSHW; k++) if (pv[k]) psh++;
      fit = (psh > (LQ_ENT - ref_cnt)) ? (LQ_ENT - ref_cnt) : psh;
      for (int k = 0; k < PSHW; k++)
        if (pv[k]) begin
          if (pk < fit) ref_q[(ref_head + ref_cnt + pk) % LQ_ENT] = int'(pi[k]);
          pk++;
        end
      ref_cnt += fit;
    end
  endfunction

  // ---- 驱动 --------------------------------------------------------------
  task automatic clear_all();
    dec_valid = '0; dec_uop = '0; ren_uop = '0; ren_old_preg = '0;
    ren_dst_is_fp = '0; ren_br_id = '0;
    iq_free = '{default: 7'd64}; iq_mem_free = 7'd96;
    rob_free = 9'd256; rob_tail = 8'd0;
    sq_free_vec = '1; sq_rsv_vec = '0; sq_free = 8'd96;
    sq_fifo_head = '{0,1,2,3,4,5}; sq_fifo_cnt = 8'd6;
    lq_free = 8'd128;
  endtask

  function automatic bit loads_ok();
    logic [LQ_ENT-1:0] avail;
    bit ok = 1'b1;
    avail = free_v & ~rsv_v;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (disp_valid[l] && ren_uop[l].is_load) begin
        if (!avail[lq_idx[l]]) ok = 1'b0;
        for (int k = l + 1; k < CORE_WIDTH; k++)
          if (disp_valid[k] && ren_uop[k].is_load && (lq_idx[k] == lq_idx[l])) ok = 1'b0;
      end
    return ok;
  endfunction

  function automatic bit ref_eq_dut();
    automatic int hd = (ref_cnt < PW) ? ref_cnt : PW;
    bit ok = 1'b1;
    for (int l = 0; l < hd; l++) if (int'(lq_fifo_head[l]) != ref_at(l)) ok = 1'b0;
    if (int'(lq_fifo_cnt) != ref_cnt) ok = 1'b0;
    return ok;
  endfunction

  function automatic bit ref_eq_avail();
    logic [LQ_ENT-1:0] m;
    bit ok = 1'b1;
    m = free_v & ~rsv_v;
    if (ref_cnt != $countones(m)) ok = 1'b0;
    for (int i = 0; i < ref_cnt; i++) if (!m[ref_at(i)]) ok = 1'b0;
    return ok;
  endfunction

  int n_cycle;
  initial begin
    free_v = '1; free_pre_q = '1; rsv_v = '0;
    rsv_land = '0; rsv_flushd = '0; rel_set = '0; flush = 1'b0; flush_d = 1'b0;
    clear_all();
    repeat (2) @(posedge clk);
    rst_n = 1;
    ref_rebuild('1);
    @(negedge clk);
    chk(int'(lq_fifo_cnt) == LQ_ENT, "reset: fifo cnt == 128");
    chk(ref_eq_dut(), "reset: fifo == model");

    for (int t = 0; t < 3000; t++) begin
      n_cycle = t;
      // ---- 本拍激励（下一拍沿生效）----
      clear_all();
      // 随机指令组（load 为主，夹 store/ALU）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        automatic int r = $urandom % 4;
        if (r == 0) begin
          dec_valid[l] = 1'b1; dec_uop[l].fu = FU_LSU;
          dec_uop[l].is_load = 1'b1; dec_uop[l].is_store = 1'b0;
        end else if (r == 1) begin
          dec_valid[l] = 1'b1; dec_uop[l].fu = FU_LSU;
          dec_uop[l].is_load = 1'b0; dec_uop[l].is_store = 1'b1;
        end else if (r == 2) begin
          dec_valid[l] = 1'b1; dec_uop[l].fu = FU_ALU;
        end
        ren_uop[l] = dec_uop[l];
      end
      // 落地（预留项真正进 LQ：free 1→0、rsv→0）
      rsv_land  = '0;
      rsv_flushd = '0;
      rel_set   = '0;
      for (int i = 0; i < LQ_ENT; i++) begin
        // 预留只有两条真实去向：① 落地（LSU 接管 ⇒ free 1→0、rsv 清）；
        //   ② 被 flush 清掉（全局 flush ⇒ 整表重建，见 flush 一拍）。这里不模拟
        //   "单点清预留"：那在真 RTL 里不存在，会让"预留项不在 FIFO"的假设失真。
        if (rsv_v[i] && (($urandom % 6) == 0)) rsv_land[i] = 1'b1;
        if (!free_v[i] && !rsv_v[i] && (($urandom % 40) == 0)) rel_set[i] = 1'b1;
      end
      flush = (($urandom % 200) == 0);

      // ---- 采样（半周期处：远离时钟沿，避免与 FIFO 的采样沿竞争）----
      #0.5;
      chk(loads_ok(), $sformatf("T1 t=%0d: dispatched load index in avail & unique", t));
      if (!flush) chk(ref_eq_avail(), $sformatf("T3 t=%0d: fifo set == avail", t));

      // ---- 模型前进（与 DUT 同一组输入）----
      if (lq_rebuild) ref_rebuild(lq_rebuild_free);
      else ref_step(lq_push_vld, lq_push_idx, int'(lq_pop_n));

      // ---- 沿：状态更新 ----
      @(posedge clk);
      free_v  <= free_nxt;
      rsv_v   <= rsv_nxt;
      flush_d <= flush;
      #0.1;
      chk(ref_eq_dut(), $sformatf("T2 t=%0d: fifo heads/cnt == model", t));
      if (!flush) chk(ref_eq_avail(), $sformatf("T3' t=%0d: model set == avail (post-edge)", t));
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

endmodule
