// tb_lsq_cnt.sv — LQ/SQ 寄存器增量计数 vs 串行 popcount 参考的等价性回归
//
// 背景：`openpif_lq`/`openpif_sq` 的 `count_o`/`free_count_o` 原先各是一条
//   80+/96 项的串行 popcount 深路径（lsu block 的 WNS endpoint）。改为寄存器
//   增量计数（`count_q`/`free_q` 基值 + 次态 `popcount(free_vec_o)` 平衡树）后，
//   I-1b 的"次态信用"语义必须保持不变（rename 在同一拍消费含本拍 alloc/release/
//   flush 事件的次态视图）。两个模块内各有一组 SIM-only 等价性断言（每拍用
//   平衡树复算参考值），本 TB 用随机激励把它们跑爆：
//     - 随机 alloc（每 lane 独立 valid/idx，含两 lane 不同 idx）；
//     - 随机 release（LQ：alloc→complete→commit→release 链；SQ：drain/commit
//       释放与提前 drain 的 cmt 释放）；
//     - 随机 flush（tag 取随机值，清年轻项）；
//     - 随机 replay 登记 / 目标达成（st_ack/fill_done）与重发派发。
//   断言零差异 ⇒ 本 TB 只报 FAIL/PASS 行；`$error` 由 Verilator 直接打印并
//   令退出码非 0。
//
// 运行：./run.sh tb_lsq_cnt（或全量 run.sh，含在 ALL_TB）。
//   期望 ≥10000 拍随机序列（10k 拍 @ 2ns/拍 = 20us 仿真时间）。
`timescale 1ns/1ps
module tb_lsq_cnt;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0, fail_cnt = 0;
  task automatic check(input bit cond, input string nm);
    pass_cnt++;
    if (!cond) begin fail_cnt++; $display("FAIL %s", nm); end
  endtask

  // ------------------------------------------------------------------ LQ ports
  logic [1:0]                lq_av, lq_ar;
  logic [1:0][ROB_W-1:0]     lq_atag;
  logic [1:0][SEQ_W-1:0]     lq_aseq;
  logic [1:0][VA_W-1:0]      lq_apc, lq_ava, lq_apa;
  logic [1:0][1:0]           lq_asize;
  logic [1:0]                lq_auns, lq_anc, lq_amm, lq_alr, lq_afp;
  logic [1:0][PREG_W-1:0]    lq_apreg, lq_apreg2;
  logic [1:0][9:0]           lq_apdu;
  logic [1:0][LQ_W-1:0]      lq_aidx;
  logic [1:0]                lq_cv, lq_cidx_v;
  logic [1:0][LQ_W-1:0]      lq_cidx;
  logic                      lq_cmt_v;
  logic [ROB_W-1:0]          lq_cmt_tag;
  logic [2:0]                lq_rsv_v;
  logic [2:0][LQ_W-1:0]      lq_rsv_idx;
  logic [2:0]                lq_rsv_mshr;
  logic [2:0][3:0]           lq_rsv_id;
  logic [2:0][SQ_W-1:0]      lq_rsv_sq;
  logic [2:0]                lq_rsv_now;
  logic                      lq_ack_v;
  logic [SQ_W-1:0]           lq_ack_i;
  logic                      lq_fill_v;
  logic [3:0]                lq_fill_id;
  logic                      lq_disp_v;
  logic [LQ_W-1:0]           lq_disp_i;
  logic                      lq_rpl_v;
  logic [LQ_W-1:0]           lq_rpl_i;
  logic                      lq_blk;
  logic [LQ_W-1:0]           lq_rd_idx;
  lsu_lq_entry_t             lq_rd_entry;
  logic                      lq_rd_lr, lq_rd_fp;
  logic [PREG_W-1:0]         lq_rd_preg, lq_rd_preg2;
  logic [9:0]                lq_rd_upd;
  logic                      lq_flush_v;
  logic [ROB_W-1:0]          lq_flush_tag;
  logic                      lq_bar_pend, lq_sq_drained;
  logic                      lq_all_done, lq_bar_ok;
  logic [LQ_W:0]             lq_count, lq_free_cnt;
  logic [LQ_ENTRIES-1:0]     lq_free_vec, lq_vld_vec, lq_fl_vec;
  logic [2:0]                lq_own_v;
  logic [2:0][LQ_W-1:0]      lq_own_idx;
  logic [2:0][ROB_W-1:0]     lq_own_tag;
  logic [2:0]                lq_own_ok;

  openpif_lq u_lq (
      .clk_i (clk), .rst_n_i (rst_n),
      .alloc_valid_i (lq_av), .alloc_ready_o (lq_ar),
      .alloc_rob_tag_i (lq_atag), .alloc_seq_i (lq_aseq),
      .alloc_pc_i (lq_apc), .alloc_va_i (lq_ava), .alloc_pa_i (lq_apa),
      .alloc_size_i (lq_asize), .alloc_uns_i (lq_auns),
      .alloc_nc_i (lq_anc), .alloc_mmio_i (lq_amm),
      .alloc_lr_i (lq_alr), .alloc_fp_i (lq_afp),
      .alloc_dst_preg_i (lq_apreg), .alloc_dst_preg2_i (lq_apreg2),
      .alloc_upd_i (lq_apdu), .alloc_idx_i (lq_aidx),
      .comp_valid_i (lq_cv), .comp_idx_i (lq_cidx),
      .cmt_valid_i (lq_cmt_v), .cmt_rob_tag_i (lq_cmt_tag),
      .rpl_set_valid_i (lq_rsv_v), .rpl_set_idx_i (lq_rsv_idx),
      .rpl_set_wait_mshr_i (lq_rsv_mshr), .rpl_set_wait_id_i (lq_rsv_id),
      .rpl_set_wait_sq_i (lq_rsv_sq), .rpl_set_nowait_i (lq_rsv_now),
      .st_ack_valid_i (lq_ack_v), .st_ack_idx_i (lq_ack_i),
      .fill_done_valid_i (lq_fill_v), .fill_done_id_i (lq_fill_id),
      .rpl_disp_valid_i (lq_disp_v), .rpl_disp_idx_i (lq_disp_i),
      .rpl_req_valid_o (lq_rpl_v), .rpl_req_idx_o (lq_rpl_i),
      .blk_o (lq_blk),
      .rd_idx_i (lq_rd_idx), .rd_entry_o (lq_rd_entry),
      .rd_is_lr_o (lq_rd_lr), .rd_is_fp_o (lq_rd_fp),
      .rd_dst_preg_o (lq_rd_preg), .rd_dst_preg2_o (lq_rd_preg2),
      .rd_upd_o (lq_rd_upd),
      .flush_valid_i (lq_flush_v), .flush_tag_i (lq_flush_tag),
      .bar_pending_i (lq_bar_pend), .sq_drained_i (lq_sq_drained),
      .all_done_o (lq_all_done), .bar_ok_o (lq_bar_ok),
      .count_o (lq_count),
      .free_count_o (lq_free_cnt), .free_vec_o (lq_free_vec),
      .vld_vec_o (lq_vld_vec), .fl_vec_o (lq_fl_vec),
      .own_chk_valid_i (lq_own_v), .own_chk_idx_i (lq_own_idx),
      .own_chk_tag_i (lq_own_tag), .own_chk_ok_o (lq_own_ok)
  );

  // ------------------------------------------------------------------ SQ ports
  logic [1:0]                sq_av, sq_ar;
  logic [1:0][ROB_W-1:0]     sq_atag;
  logic [1:0][SEQ_W-1:0]     sq_aseq;
  logic [1:0][PA_W-1:0]      sq_apa;
  logic [1:0][1:0]           sq_asize;
  logic [1:0][63:0]          sq_adata, sq_adata2;
  logic [1:0]                sq_apair, sq_anc, sq_amm, sq_asc, sq_afault;
  logic [1:0][SQ_W-1:0]      sq_aidx;
  logic                      sq_ead_wr_v;      // ead_wr_valid_i 驱动（避免与 ead_valid_o 视图同名）
  logic [SQ_W-1:0]           sq_ead_wr_i;      // ead_wr_idx_i
  logic [11:0]               sq_ead_wr_off;    // ead_wr_off_i
  logic [4:0]                sq_ead_wr_nb;     // ead_wr_nbytes_i
  logic [SEQ_W-1:0]          sq_ead_wr_seq;    // ead_wr_seq_i
  logic [SEQ_W-1:0]          sq_po_base;
  logic                      sq_ead_ack_v;
  logic [SQ_W-1:0]           sq_ead_ack_i;
  logic                      sq_ead_ack_view;
  logic [SQ_ENTRIES-1:0]     sq_ead_v, sq_ead_xpage;
  logic [SQ_ENTRIES-1:0][11:0]    sq_ead_off;
  logic [SQ_ENTRIES-1:0][4:0]      sq_ead_nbytes;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_ead_seq;
  logic [3:0]                sq_cmt_v;
  logic [3:0][SQ_W-1:0]      sq_cmt_idx;
  logic                      sq_dr_v;
  logic [SQ_W-1:0]           sq_dr_i;
  openpif_lsu_pkg::lsu_sq_entry_t sq_dr_entry;
  logic                      sq_dr_lo, sq_dr_ack;
  logic [SQ_ENTRIES-1:0]     sq_hd_excl;
  logic [SQ_ENTRIES-1:0]     sq_cam_v, sq_cam_pa_v, sq_cam_data_v, sq_cam_nb_v,
                             sq_cam_seq_v, sq_cam_nc_v, sq_cam_sc_v, sq_cam_pair_v;
  logic [SQ_ENTRIES-1:0][PA_W-1:0]    sq_cam_pa;      // cam_pa_o
  logic [SQ_ENTRIES-1:0]     sq_cam_nc, sq_cam_sc, sq_cam_pair;
  logic [SQ_ENTRIES-1:0][63:0]        sq_cam_data;    // cam_data_o
  logic [SQ_ENTRIES-1:0][4:0]         sq_cam_nbytes;  // cam_nbytes_o
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0]   sq_cam_seq;     // cam_seq_o
  logic                      sq_full, sq_empty, sq_cmt_pend;
  logic [SQ_W:0]             sq_count, sq_free_cnt;
  logic [SQ_ENTRIES-1:0]     sq_free_vec;
  logic                      sq_flush_v;
  logic [ROB_W-1:0]          sq_flush_tag;
  // 每 slot 的稳定 PA 种子：early-write 的 off 与 alloc 的 pa[11:0] 都从这里取，
  //   保证 D-1 断言 "eadoff_q == new_entry.pa[11:0]" 在随机激励下永远一致
  //   （真实设计里两者来自同一条 store 的同一有效地址，天然相等）。
  logic [PA_W-1:0] sq_slot_pa [SQ_ENTRIES];

  openpif_sq u_sq (
      .clk_i (clk), .rst_n_i (rst_n),
      .alloc_valid_i (sq_av), .alloc_ready_o (sq_ar),
      .alloc_rob_tag_i (sq_atag), .alloc_seq_i (sq_aseq),
      .alloc_pa_i (sq_apa), .alloc_size_i (sq_asize),
      .alloc_data_i (sq_adata), .alloc_data2_i (sq_adata2),
      .alloc_pair_i (sq_apair), .alloc_nc_i (sq_anc), .alloc_mmio_i (sq_amm),
      .alloc_sc_i (sq_asc), .alloc_fault_i (sq_afault),
      .alloc_idx_i (sq_aidx),
      .ead_wr_valid_i (sq_ead_wr_v), .ead_wr_idx_i (sq_ead_wr_i),
      .ead_wr_off_i (sq_ead_wr_off), .ead_wr_nbytes_i (sq_ead_wr_nb),
      .ead_wr_seq_i (sq_ead_wr_seq), .po_base_i (sq_po_base),
      .ead_ack_valid_o (sq_ead_ack_v), .ead_ack_idx_o (sq_ead_ack_i),
      .ead_ack_view_o (sq_ead_ack_view),
      .ead_valid_o (sq_ead_v), .ead_off_o (sq_ead_off),
      .ead_nbytes_o (sq_ead_nbytes), .ead_seq_o (sq_ead_seq),
      .ead_xpage_o (sq_ead_xpage),
      .cmt_valid_i (sq_cmt_v), .cmt_idx_i (sq_cmt_idx),
      .dr_valid_o (sq_dr_v), .dr_idx_o (sq_dr_i), .dr_entry_o (sq_dr_entry),
      .dr_lo_done_i (sq_dr_lo), .dr_ack_i (sq_dr_ack),
      .hd_excl_i (sq_hd_excl),
      .cam_valid_o (sq_cam_v), .cam_pa_o (sq_cam_pa), .cam_data_o (sq_cam_data),
      .cam_nbytes_o (sq_cam_nbytes), .cam_seq_o (sq_cam_seq),
      .cam_nc_o (sq_cam_nc), .cam_sc_o (sq_cam_sc), .cam_pair_o (sq_cam_pair),
      .flush_valid_i (sq_flush_v), .flush_tag_i (sq_flush_tag),
      .full_o (sq_full), .empty_o (sq_empty), .cmt_pend_o (sq_cmt_pend),
      .count_o (sq_count), .free_count_o (sq_free_cnt), .free_vec_o (sq_free_vec)
  );

  // ------------------------------------------------------------------ 激励
  logic [63:0] r;      // 64-bit 随机源
  task automatic rnd(input int lo, input int hi);
    // 取 [lo,hi] 闭区间
    r = $urandom;
    r = (r % (hi - lo + 1)) + lo;
  endtask

  int unsigned seed;

  // 每拍随机激励生成（返回本拍驱动组合）。所有事件都允许同拍并发 ——
  //   断言的正确性不依赖"事件互斥"，而依赖模块内部的优先级设计。
  task automatic drive();
    int unsigned k;
    k = $urandom;
    r = k;
    // LQ alloc：每 lane 独立
    lq_av[0]     = (r % 3 == 0);
    lq_av[1]     = (r % 5 == 0);
    lq_aidx[0]   = LQ_W'(r % LQ_ENTRIES);
    lq_aidx[1]   = LQ_W'((r/3) % LQ_ENTRIES);
    lq_atag[0]   = ROB_W'((r/7) % 256);
    lq_atag[1]   = ROB_W'((r/11) % 256);
    lq_aseq[0]   = SEQ_W'((r/13) % 65536);
    lq_aseq[1]   = SEQ_W'((r/17) % 65536);
    lq_apc[0]    = '0; lq_apc[1]    = '0;
    lq_ava[0]    = '0; lq_ava[1]    = '0;
    lq_apa[0]    = '0; lq_apa[1]    = '0;
    lq_asize[0]  = '0; lq_asize[1]  = '0;
    lq_auns[0]   = '0; lq_auns[1]   = '0;
    lq_anc[0]    = (r % 23 == 0); lq_anc[1] = (r % 29 == 0);
    lq_amm[0]    = '0; lq_amm[1]    = '0;
    lq_alr[0]    = '0; lq_alr[1]    = '0;
    lq_afp[0]    = '0; lq_afp[1]    = '0;
    lq_apreg[0]  = PREG_W'(r % 512); lq_apreg[1]  = PREG_W'(r % 512);
    lq_apreg2[0] = '0; lq_apreg2[1] = '0;
    lq_apdu[0]   = '0; lq_apdu[1]   = '0;
    // LQ complete：2 lane。盲选索引后仅当该 slot 已分配才放行，避免 RTL 的
    //   "complete idx not allocated" 断言被随机激励误触发（vld_q 取自 DUT 影子）。
    lq_cidx[0] = LQ_W'(r % LQ_ENTRIES); lq_cidx[1] = LQ_W'((r/3) % LQ_ENTRIES);
    lq_cv[0] = (r % 4 == 0) && u_lq.vld_q[lq_cidx[0]];
    lq_cv[1] = (r % 6 == 0) && u_lq.vld_q[lq_cidx[1]];
    // LQ commit 广播
    lq_cmt_v   = (r % 3 == 0);
    lq_cmt_tag = ROB_W'((r/5) % 256);
    // LQ replay 登记：3 lane
    lq_rsv_v[0] = (r % 7 == 0); lq_rsv_v[1] = (r % 9 == 0); lq_rsv_v[2] = (r % 11 == 0);
    lq_rsv_idx[0] = LQ_W'(r % LQ_ENTRIES);
    lq_rsv_idx[1] = LQ_W'((r/3) % LQ_ENTRIES);
    lq_rsv_idx[2] = LQ_W'((r/5) % LQ_ENTRIES);
    lq_rsv_mshr[0] = (r % 13 == 0); lq_rsv_mshr[1] = (r % 15 == 0); lq_rsv_mshr[2] = (r % 17 == 0);
    lq_rsv_id[0] = 4'(r % 16); lq_rsv_id[1] = 4'((r/3) % 16); lq_rsv_id[2] = 4'((r/5) % 16);
    lq_rsv_sq[0] = SQ_W'(r % SQ_ENTRIES); lq_rsv_sq[1] = SQ_W'((r/3) % SQ_ENTRIES); lq_rsv_sq[2] = SQ_W'((r/5) % SQ_ENTRIES);
    lq_rsv_now[0] = '0; lq_rsv_now[1] = '0; lq_rsv_now[2] = '0;
    // LQ 目标达成广播
    lq_ack_v   = (r % 5 == 0); lq_ack_i = SQ_W'(r % SQ_ENTRIES);
    lq_fill_v  = (r % 7 == 0); lq_fill_id = 4'(r % 16);
    // LQ 重发派发
    lq_disp_v  = (r % 4 == 0); lq_disp_i = LQ_W'(r % LQ_ENTRIES);
    // LQ flush
    lq_flush_v   = (r % 11 == 0);
    lq_flush_tag = ROB_W'((r/7) % 256);
    // LQ 屏障/排空
    lq_bar_pend   = (r % 13 == 0);
    lq_sq_drained = (r % 17 != 0);
    // LQ 读口
    lq_rd_idx = LQ_W'(r % LQ_ENTRIES);
    // LQ own-check
    lq_own_v[0] = '0; lq_own_v[1] = '0; lq_own_v[2] = '0;
    // SQ alloc：每 lane 独立
    sq_av[0]   = (r % 3 == 1); sq_av[1]   = (r % 5 == 1);
    sq_aidx[0] = SQ_W'(r % SQ_ENTRIES); sq_aidx[1] = SQ_W'((r/3) % SQ_ENTRIES);
    sq_atag[0] = ROB_W'((r/7) % 256); sq_atag[1] = ROB_W'((r/11) % 256);
    sq_aseq[0] = SEQ_W'((r/13) % 65536); sq_aseq[1] = SEQ_W'((r/17) % 65536);
    // pa 取每 slot 的稳定种子（见 sq_slot_pa 声明），与 early-write 的 off 同源。
    sq_apa[0]  = sq_slot_pa[sq_aidx[0]];
    sq_apa[1]  = sq_slot_pa[sq_aidx[1]];
    sq_asize[0] = '0; sq_asize[1] = '0;
    sq_adata[0] = '0; sq_adata[1] = '0;
    sq_adata2[0] = '0; sq_adata2[1] = '0;
    sq_apair[0] = '0; sq_apair[1] = '0;
    sq_anc[0] = '0; sq_anc[1] = '0;
    sq_amm[0] = '0; sq_amm[1] = '0;
    sq_asc[0] = '0; sq_asc[1] = '0;
    sq_afault[0] = '0; sq_afault[1] = '0;
    // SQ 早期地址写（D-1）。early-write 只在槽未分配时被接受（I-383），故可能给
    //   未分配槽留下 eadv 影子并在后续拍被"eadv 幽灵"断言检查；该断言用**当前**
    //   po_base 减影子 seq。令 po_base 恒定、early seq 恒在其下方 <64，则任一拍
    //   检查都有 d = po_base - eadseq < 256，消除 TB 侧幽灵误报。
    sq_po_base        = SEQ_W'(65535);
    sq_ead_wr_v       = (r % 23 == 0);
    sq_ead_wr_i       = SQ_W'(r % SQ_ENTRIES);
    sq_ead_wr_off     = sq_slot_pa[sq_ead_wr_i][11:0];
    sq_ead_wr_nb      = 5'(r % 16);
    sq_ead_wr_seq     = SEQ_W'(65535 - (r % 64));
    // SQ commit 4 lane：盲选索引后，仅当该 slot 当前已分配才放行
    //   （否则 RTL 的 I-08 "commit idx not allocated" 断言会被随机激励误触发）。
    //   vld_q 取自 DUT 影子（--public-flat-rw 暴露），代表上一拍更新后的分配状态。
    sq_cmt_idx[0] = SQ_W'(r % SQ_ENTRIES); sq_cmt_idx[1] = SQ_W'((r/3) % SQ_ENTRIES);
    sq_cmt_idx[2] = SQ_W'((r/5) % SQ_ENTRIES); sq_cmt_idx[3] = SQ_W'((r/7) % SQ_ENTRIES);
    sq_cmt_v[0] = (r % 7 == 0)  && u_sq.vld_q[sq_cmt_idx[0]];
    sq_cmt_v[1] = (r % 9 == 0)  && u_sq.vld_q[sq_cmt_idx[1]];
    sq_cmt_v[2] = (r % 11 == 0) && u_sq.vld_q[sq_cmt_idx[2]];
    sq_cmt_v[3] = (r % 13 == 0) && u_sq.vld_q[sq_cmt_idx[3]];
    // SQ drain ack / lo_done
    sq_dr_lo  = (r % 17 == 0);
    sq_dr_ack = (r % 5 == 0);
    // SQ flush
    sq_flush_v   = (r % 13 == 0);
    sq_flush_tag = ROB_W'((r/9) % 256);
    // SQ hd_excl
    sq_hd_excl = '0;
  endtask

  initial begin
    seed = 32'hDEAD_BEEF;
    // 复位
    lq_av = '0; lq_ar = '0; lq_atag = '0; lq_aseq = '0;
    lq_apc = '0; lq_ava = '0; lq_apa = '0; lq_asize = '0;
    lq_auns = '0; lq_anc = '0; lq_amm = '0; lq_alr = '0; lq_afp = '0;
    lq_apreg = '0; lq_apreg2 = '0; lq_apdu = '0; lq_aidx = '0;
    lq_cv = '0; lq_cidx_v = '0; lq_cidx = '0; lq_cmt_v = '0; lq_cmt_tag = '0;
    lq_rsv_v = '0; lq_rsv_idx = '0; lq_rsv_mshr = '0; lq_rsv_id = '0;
    lq_rsv_sq = '0; lq_rsv_now = '0; lq_ack_v = '0; lq_ack_i = '0;
    lq_fill_v = '0; lq_fill_id = '0; lq_disp_v = '0; lq_disp_i = '0;
    lq_rd_idx = '0; lq_flush_v = '0; lq_flush_tag = '0;
    lq_bar_pend = '0; lq_sq_drained = '0; lq_own_v = '0;
    lq_own_idx = '0; lq_own_tag = '0;
    sq_av = '0; sq_ar = '0; sq_atag = '0; sq_aseq = '0; sq_apa = '0;
    sq_asize = '0; sq_adata = '0; sq_adata2 = '0; sq_apair = '0;
    sq_anc = '0; sq_amm = '0; sq_asc = '0; sq_afault = '0; sq_aidx = '0;
    sq_ead_wr_v = '0; sq_ead_wr_i = '0; sq_ead_wr_off = '0; sq_ead_wr_nb = '0;
    sq_ead_wr_seq = '0; sq_po_base = '0;
    sq_cmt_v = '0; sq_cmt_idx = '0; sq_dr_lo = '0; sq_dr_ack = '0;
    sq_hd_excl = '0; sq_flush_v = '0; sq_flush_tag = '0;
    for (int i = 0; i < SQ_ENTRIES; i++) sq_slot_pa[i] = PA_W'($urandom);

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
    check(lq_count == '0 && sq_count == '0, "empty at reset");
    check(lq_free_cnt == (LQ_W+1)'(LQ_ENTRIES) && sq_free_cnt == (SQ_W+1)'(SQ_ENTRIES),
          "free count full at reset");
  end

  // I-185 等价监视：SQ free_count_o 恒等于次态空闲位图 |free_vec_o|（每拍）。
  // 这是增量计数 vs 位图口径的同拍一致性；不一致由 $error 之外的文件留痕。
  integer mon_fd;
  initial mon_fd = $fopen("/tmp/tb_lsq_cnt_mon.log", "w");
  always_ff @(posedge clk) begin
    if (rst_n && (int'(sq_free_cnt) != $countones(sq_free_vec))) begin
      $fwrite(mon_fd, "MON-185 t=%0t sq_free=%0d |fv|=%0d count_q=%0d\n",
             $time, sq_free_cnt, $countones(sq_free_vec), u_sq.count_q);
      $fflush(mon_fd);
    end
  end
  initial begin
    // 随机回归：10k+ 拍。drive() 在复位期间不驱动（否则 reset 检查与随机激励
    //   存在同拍竞态：drive 跑在 t=0，复位刚释放的那拍可能恰好 drive 进一次 alloc）。
    @(posedge rst_n);
    @(negedge clk);
    for (int t = 0; t < 12000; t++) begin
      drive();
      @(negedge clk);
    end
    @(negedge clk);
    @(negedge clk);
    #1;

    check($isunknown(lq_count) == 0 && $isunknown(sq_count) == 0, "counts known");
    check(lq_count >= 0 && lq_count <= LQ_ENTRIES, "lq count range");
    check(sq_count >= 0 && sq_count <= SQ_ENTRIES, "sq count range");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #50000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt + 1);
    $finish;
  end

endmodule