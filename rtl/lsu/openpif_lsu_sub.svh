// =============================================================================
// openpif_lsu_sub.svh — 子模块例化与互连
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：AGU/LQ/SQ/AMO/L1D/nc_path/PTW 的例化与接线（含 L1D tag/data 口与 nc 通道）
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §3 §15
// @agent-caution 例化名与端口名是层次契约（TB/综合/dont_touch 依赖），不得改名
// =============================================================================
  // ---------------------------------------------------------------------
  // 子模块
  // ---------------------------------------------------------------------
  // LQ/SQ 落位用的 nc/mmio（子模块端口里先用到；DC 要求声明先于使用，否则隐式 1bit
  // 网被自动声明，后面再显式声明会报 VER-954 "already defined"）。
  logic [1:0] cand_nc, cand_mmio;

  openpif_lsu_agu u_agu (
      .base_i      (agu_base),
      .imm_i       (agu_imm),
      .idx_i       (agu_idx),
      .idx_sh_i    (agu_idx_sh),
      .idx_en_i    (agu_idx_en),
      .size_i      (agu_size),
      .amo_i       (agu_amo),
      .fp_i        (agu_fp),
      .mm_i        (mm_i),
      .va_o        (agu_va),
      .off_o       (agu_off),
      .nbytes_o    (agu_nbytes),
      .be_lo_o     (agu_belo),
      .be_hi_o     (agu_behi),
      .cross_win_o (agu_xwin),
      .cross4k_o   (agu_x4k),
      .misalign_o  (agu_misalign)
  );

  openpif_lq u_lq (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .alloc_valid_i       (lq_av),
      .alloc_ready_o       (lq_ar),
      .alloc_rob_tag_i     ({issue_uop_i[1].rob_tag, issue_uop_i[0].rob_tag}),
      .alloc_seq_i         ({seq1, seq0}),
      .alloc_pc_i          ({issue_uop_i[1].pc, issue_uop_i[0].pc}),
      .alloc_va_i          (agu_va),
      .alloc_pa_i          ({cand[1].pa, cand[0].pa}),
      .alloc_size_i        (agu_size),
      .alloc_uns_i         ({issue_uop_i[1].mem_unsigned, issue_uop_i[0].mem_unsigned}),
      .alloc_nc_i          (cand_nc),
      .alloc_mmio_i        (cand_mmio),
      .alloc_lr_i          (u_is_lr),
      .alloc_fp_i          (u_is_fp),
      .alloc_dst_preg_i    ({issue_uop_i[1].dst_preg[0], issue_uop_i[0].dst_preg[0]}),
      // I-110：第二目的 preg（成对 load）；0 = 单目的
      .alloc_dst_preg2_i   ({issue_uop_i[1].dst_preg[1], issue_uop_i[0].dst_preg[1]}),
      // I-131：基址回写信息 `{en, ia, inc[7:0]}`（IA/IB 形态；其余恒 0）
      .alloc_upd_i         ({{u_is_upd[1], u_upd_ia[1], u_upd_inc[1][7:0]},
                             {u_is_upd[0], u_upd_ia[0], u_upd_inc[0][7:0]}}),
      .alloc_idx_i         (issue_lq_idx_i),
      .comp_valid_i        (lq_comp_v),
      .comp_idx_i          (lq_comp_i),
      .cmt_valid_i         (ld_cmt_valid_i),
      .cmt_rob_tag_i       (ld_cmt_tag_i),
      .rpl_set_valid_i     (lq_rset_v),
      .rpl_set_idx_i       (lq_rset_i),
      .rpl_set_wait_mshr_i (lq_rset_mshr),
      .rpl_set_wait_id_i   (lq_rset_id),
      .rpl_set_wait_sq_i   (lq_rset_sq),
      .rpl_set_nowait_i    (lq_rset_nowait),
      .st_ack_valid_i      (lq_st_ack_v),
      .st_ack_idx_i        (lq_st_ack_i),
      .fill_done_valid_i   (lq_fill_v),
      .fill_done_id_i      (lq_fill_id),
      .rpl_disp_valid_i    (lq_disp_v),
      .rpl_disp_idx_i      (lq_disp_i),
      .rpl_req_valid_o     (lq_rpl_v),
      .rpl_req_idx_o       (lq_rpl_i),
      .blk_o               (lq_blk),
      .rd_idx_i            (lq_rpl_i),
      .rd_entry_o          (lq_rd_entry),
      .rd_is_lr_o          (lq_rd_is_lr),
      .rd_is_fp_o          (lq_rd_is_fp),
      .rd_dst_preg_o       (lq_rd_dst_preg),
      .rd_dst_preg2_o      (lq_rd_dst_preg2),
      .rd_upd_o            (lq_rd_upd),
      .flush_valid_i       (flush_valid_i),
      .flush_tag_i         (flush_tag_i),
      // 屏障感知排空（I-141）：屏障在途 + 已退休 store 全部写回 ⇒ 剩下"等 store
      //   写回"的重放项必然是屏障自环项，屏障不得依赖它（否则永远等不到）。
      .bar_pending_i       (bar_pending_q),
      .sq_drained_i        (sq_bar_ok),
      .all_done_o          (lq_all_done),
      .bar_ok_o            (lq_bar_ok),
      .count_o             (lq_count),
      .free_count_o        (lq_free_o),
      .free_vec_o          (lq_free_vec_o),
      .vld_vec_o           (lq_vld_vec),
      .fl_vec_o            (lq_fl_vec),
      .own_chk_valid_i     (lq_own_chk_valid),
      .own_chk_idx_i       (lq_own_chk_idx),
      .own_chk_tag_i       (lq_own_chk_tag),
      .own_chk_ok_o        (lq_own_chk_ok)
  );

  openpif_sq u_sq (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .alloc_valid_i (sq_av),
      .alloc_ready_o (sq_ar),
      .alloc_rob_tag_i({issue_uop_i[1].rob_tag, issue_uop_i[0].rob_tag}),
      .alloc_seq_i   ({seq1, seq0}),
      .alloc_pa_i    ({cand[1].pa, cand[0].pa}),
      .alloc_size_i  (agu_size),
      .alloc_data_i  ({cand[1].sdata, cand[0].sdata}),
      // I-110 成对 store：第二笔被存值 + 标记随项保存（数据必须保到退休后 drain）
      .alloc_data2_i ({cand[1].sdata2, cand[0].sdata2}),
      .alloc_pair_i  ({cand[1].is_pair_store, cand[0].is_pair_store}),
      .alloc_nc_i    (cand_nc),
      .alloc_mmio_i  (cand_mmio),
      .alloc_sc_i    (u_is_sc),
      .alloc_fault_i (sq_alloc_fault),
      .alloc_idx_i   (issue_sq_idx_i),
      // ---- D-1 早期地址写口：本波（LSU 段）驱动接 0，通路先建 ----
      //   驱动侧 = 前端 store AGU + PRF rs1 读口（`rtl/exec` + `rtl/rename`），
      //   接口/hunk 清单见 reports/experiment/mem_parallel_study_20261126.md §10。
      //   接上后 I1 用它做 load 页内偏移 vs 更老 store 页内偏移的别名检查（`sq_ead_*`），
      //   再把 `openpif_iq` 的 `STORE_ORDER` 门删掉。
      .ead_wr_valid_i (ead_wr_valid_i),
      .ead_wr_idx_i   (ead_wr_idx_i),
      .ead_wr_off_i   (ead_wr_off_i),
      .ead_wr_nbytes_i(ead_wr_nbytes_i),
      .ead_wr_seq_i   (ead_wr_seq),
      .po_base_i      (po_base),
      .ead_ack_valid_o(so_ead_ack_valid_o),
      .ead_ack_idx_o  (so_ead_ack_idx_o),
      .ead_ack_view_o (so_ead_ack_view_o),
      .ead_valid_o    (sq_ead_valid),
      .ead_off_o      (sq_ead_off),
      .ead_nbytes_o   (sq_ead_nbytes),
      .ead_seq_o      (sq_ead_seq),
      .ead_xpage_o    (sq_ead_xpage),
      .cmt_valid_i   (cmt_valid_i),
      .cmt_idx_i     (cmt_sq_idx_i),
      .dr_valid_o    (sq_dr_v),
      .dr_idx_o      (sq_dr_i),
      .dr_entry_o    (sq_dr_entry),
      .dr_lo_done_i  (sq_dr_lo_done),
      .dr_ack_i      (sq_dr_ack),
      .hd_excl_i     (sq_amo_q | sq_upd_q),
      .cam_valid_o   (sq_cam_v),
      .cam_pa_o      (sq_cam_pa),
      .cam_data_o    (sq_cam_data),
      .cam_nbytes_o  (sq_cam_nbytes),
      .cam_seq_o     (sq_cam_seq),
      .cam_nc_o      (sq_cam_nc),
      .cam_sc_o      (sq_cam_sc),
      .cam_pair_o    (sq_cam_pair),
      .flush_valid_i (flush_valid_i),
      .flush_tag_i   (flush_tag_i),
      .full_o        (sq_full),
      .empty_o       (sq_empty),
      .cmt_pend_o    (sq_cmt_pend),
      .count_o       (sq_count),
      .free_count_o  (sq_free_o),
      .free_vec_o    (sq_free_vec_o)
  );

  openpif_amo u_amo (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .rmw_op_i         (op_m1[0].amo_op),
      .rmw_size_i       (op_m1[0].size),
      .rmw_old_i        (m1_amo_old[0]),
      .rmw_operand_i    (op_m1[0].sdata),
      .rmw_new_o        (amo_rmw_new_raw),
      // 可缓存 LR（M1 完成）与 nc LR（NC 响应完成）共用置位口
      .resv_set_valid_i ((resv_set_v | resv_set_v_nc)),
      .resv_set_pa_i    (resv_set_v_nc ? resv_set_pa_nc   : resv_set_pa),
      .resv_set_size_i  (resv_set_v_nc ? resv_set_size_nc : resv_set_size),
      .resv_chk_valid_i (|sc_chk_v),
      .resv_chk_pa_i    (resv_chk_pa),
      .resv_chk_size_i  (resv_chk_size),
      .resv_hit_o       (resv_hit),
      .resv_clear_i     (resv_clear),
      .st_wr_valid_i    (st_wr_v),
      .st_wr_pa_i       (st_wr_pa),
      .resv_set_seq_i   (resv_set_v_nc ? resv_set_seq_nc : resv_set_seq),
      .resv_set_global_i(resv_set_v_nc ? resv_set_global_nc : 1'b0),
      .resv_global_o    (resv_global),
      .st_wr_seq_i      (st_wr_seq),
      .resv_valid_o     (resv_valid)
  );

  // ---- PTW 只读 probe 互连（声明前置：L1D 例化就要用；DC 要求先声明后使用）--
  logic                 ptw_busy_q;       // 一次 probe 在途（L1D 比较 + 可能的 L2 往返）
  logic                 ptw_l1d_v, ptw_l1d_r;
  logic                 ptw_l1d_hit, ptw_l1d_miss;
  logic [63:0]          ptw_l1d_data;
  logic                 ptw_l1d_err;
  logic [PA_W-1:0]      ptw_pa_q;         // 受理时的探测地址（8 B 对齐）
  logic                 ptw_nc_go_q;      // miss 后待发 NC 读
  logic                 ptw_nc_v, ptw_nc_r, ptw_nc_done;
  logic [63:0]          ptw_nc_data;
  logic                 ptw_nc_err;
  logic                 ptw_rsp_v_q;
  logic [63:0]          ptw_rsp_data_q;
  logic                 ptw_rsp_err_q;
  // fence.i clean-all 互连（fence 通道：fence.i / fence.tso）
  logic                 l1d_clean_req;
  logic                 l1d_clean_done;
  logic                 l1d_dirty_any;
  // CustCmo 整表维护互连（req 是寄存器输出，kind 与之同拍）
  logic                 l1d_cmo_req;
  logic [1:0]           l1d_cmo_kind;
  logic                 l1d_cmo_done_w;

  assign l1d_cmo_req  = cmo_l1d_req_q;
  assign l1d_cmo_kind = cmo_l1d_kind_q;
  assign l1d_cmo_done = l1d_cmo_done_w;

  logic                 ptw_nc_l2_v, ptw_l2_req_r, ptw_nc_l2_rsp_v;
  logic [2:0]           ptw_nc_l2_type;
  logic [PA_W-1:0]      ptw_nc_l2_pa;
  logic [3:0]           ptw_nc_l2_id;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 ptw_nc_is_store_dum, ptw_nc_is_fp_dum, ptw_nc_busy_dum;
  logic [6:0]           ptw_nc_idx_dum;
  logic [ROB_W-1:0]     ptw_nc_tag_dum;
  logic [63:0]          ptw_nc_wdata_dum;   // probe 只读，写数据/选通恒 0
  logic [7:0]           ptw_nc_wstrb_dum;
  /* verilator lint_on UNUSEDSIGNAL */

  logic        l1d_ecc_fatal;
  logic [2:0]  l1d_ecc_ramid;

  openpif_l1d u_l1d (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      // RVV S3：标量优先 —— 向量只在标量本拍没有 lane0 读请求时占该口
      //   （`*_go` 在 decl 声明、在 `openpif_lsu_vmem.svh` 组合生成）。
      .ld_req_valid_i     ({ld_req_v[1], ld_req_v[0] | vec_ld_go}),
      .ld_req_ready_o     (ld_req_r),
      .ld_req_pa_i        ({ld_req_pa[1], vec_ld_go ? vec_ld_pa : ld_req_pa[0]}),
      .ld_req_off_i       ({ld_req_off[1], vec_ld_go ? vec_ld_off : ld_req_off[0]}),
      .ld_req_nbytes_i    ({ld_req_nbytes[1], vec_ld_go ? vec_ld_nbytes
                                                       : ld_req_nbytes[0]}),
      .ld_rsp_valid_o     (ld_rsp_v),
      .ld_rsp_hit_o       (ld_rsp_hit),
      .ld_rsp_miss_o      (ld_rsp_miss),
      .ld_rsp_mshr_full_o (ld_rsp_full),
      .ld_rsp_miss_id_o   (ld_rsp_miss_id),
      .ld_rsp_off_o       (ld_rsp_off),
      .ld_rsp_nbytes_o    (ld_rsp_nbytes),
      .ld_rsp_win_o       (ld_rsp_win),
      // 写口：标量 drain 优先，向量 store 只在标量没有在途写请求时占口。
      .st_valid_i         (l1d_st_v | vec_st_go),
      .st_ready_o         (l1d_st_r),
      .st_pa_i            (vec_st_go ? vec_st_pa : l1d_st_pa),
      .st_data_i          (vec_st_go ? vec_st_data : l1d_st_data),
      .st_be_i            (vec_st_go ? vec_st_be : l1d_st_be),
      .st_done_o          (l1d_st_done),
      .st_miss_o          (l1d_st_miss),
      .l2_req_valid_o     (l1d_l2_req_v),
      .l2_req_ready_i     (l1d_l2_req_r),
      .l2_req_type_o      (l1d_l2_req_type),
      .l2_req_pa_o        (l1d_l2_req_pa),
      .l2_req_id_o        (l1d_l2_req_id),
      .l2_rsp_valid_i     (l1d_l2_rsp_v),
      .l2_rsp_id_i        (l2_rsp_id_i),
      .l2_rsp_data_i      (l2_rsp_data_i),
      .l2_rsp_err_i       (l2_rsp_err_i),
      .l2_wr_valid_o      (l2_wr_valid_o),
      .l2_wr_ready_i      (l2_wr_ready_i),
      .l2_wr_pa_o         (l2_wr_pa_o),
      .l2_wr_data_o       (l2_wr_data_o),
      // PTW 只读 probe（memory.md §5.1）
      .probe_req_valid_i  (ptw_l1d_v),
      .probe_req_ready_o  (ptw_l1d_r),
      .probe_req_pa_i     (ptw_probe_req_addr_i),
      .probe_hit_o        (ptw_l1d_hit),
      .probe_miss_o       (ptw_l1d_miss),
      .probe_data_o       (ptw_l1d_data),
      .probe_err_o        (ptw_l1d_err),
      .clean_all_req_i    (l1d_clean_req),
      .clean_all_done_o   (l1d_clean_done),
      .dirty_any_o        (l1d_dirty_any),
      // CustCmo 整表维护（dcache.call / ciall / iall 的真实执行面）
      .cmo_req_i          (l1d_cmo_req),
      .cmo_kind_i         (l1d_cmo_kind),
      .cmo_done_o         (l1d_cmo_done_w),
      // CustCmo 按行维护（I-595：ex_sys 序列化点直驱，LSU 只透传）
      .line_cmo_req_i     (line_cmo_req_i),
      .line_cmo_op_i      (line_cmo_op_i),
      .line_cmo_sw_i      (line_cmo_sw_i),
      .line_cmo_pa_i      (line_cmo_pa_i),
      .line_cmo_done_o    (line_cmo_done_o),
      .fill_done_valid_o  (l1d_fill_v),
      .fill_done_id_o     (l1d_fill_id),
      .mshr_full_o        (l1d_mshr_full),
      .evt_miss_o         (l1d_evt_miss),
      .l2_rsp_err_o       (l1d_rsp_err),
      .parity_err_o       (l1d_parity),
      .ecc_fatal_o        (l1d_ecc_fatal),
      .ecc_ramid_o        (l1d_ecc_ramid),
      // E1（B 级）快口：命中延迟 2 拍时本拍即出数（L1D_FASTHIT=0 时恒 0）
      .ld_e1_valid_o      (ld_e1_v),
      .ld_e1_hit_o        (ld_e1_hit),
      .ld_e1_off_o        (ld_e1_off),
      .ld_e1_nbytes_o     (ld_e1_nbytes),
      .ld_e1_win_o        (ld_e1_win),
      .st_wr_pulse_o      (l1d_st_wr_pulse),
      .st_wr_sw_o         (l1d_st_wr_sw),
      .st_wr_be_o         (l1d_st_wr_be),
      .st_wr_tag_o        (l1d_st_wr_tag),
      // Phase-2 一致性：LSU 集成层不接（COH_EN 缺省 0，全部 tie-off）。
      //   多核一致性由簇级 `rtl/ciu/` 在本层之外接入；见 spec/design/ace_if.md。
      .coh_own_req_o      (),
      .coh_own_addr_o     (),
      .coh_own_gnt_i      (1'b0),
      .snp_valid_i        (1'b0),
      .snp_ready_o        (),
      .snp_addr_i         ('0),
      .snp_op_i           ('0),
      .snp_done_o         (),
      .snp_hit_o          (),
      // DVM（sfence.vma 广播）同属簇级接入：本层不接，ready/done 恒 0。
      .dvm_valid_i        (1'b0),
      .dvm_ready_o        (),
      .dvm_op_i           (2'd0),
      .dvm_asid_i         (16'd0),
      .dvm_va_i           ('0),
      .dvm_done_o         (),
      .amo_lock_req_i     (1'b0),
      .amo_lock_enq       ({1'b0, 1'b0}),
      .amo_lock_enq_idx   ('{default: '0}),
      .sq_dr_i            (sq_dr_i),
      .amo_lock_gnt_o     (),
      .amo_lock_idx_o     (),
      .l1i_req_id_i       (3'd0),
      .l1i_rsp_id_o       ()
  );

  // DC 要求「先声明后使用」（VER-956/VER-954）：以下信号在本文件后面才声明，前置到使用之前（仅搬声明）。
  logic        nc_req_store;
  logic [PA_W-1:0] nc_req_pa;
  logic [3:0]  nc_req_off, nc_req_nbytes;
  logic        nc_req_uns;
  logic        nc_req_fp;
  logic [63:0] nc_req_wdata;
  logic [ROB_W-1:0] nc_req_tag;
  logic [6:0]  nc_req_idx;
  openpif_lsu_nc_path u_nc (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n_i),
      .req_valid_i    (nc_req_v),
      .req_ready_o    (nc_req_r),
      .req_is_store_i (nc_req_store),
      .req_pa_i       (nc_req_pa),
      .req_off_i      (nc_req_off),
      .req_nbytes_i   (nc_req_nbytes),
      .req_uns_i      (nc_req_uns),
      .req_is_fp_i    (nc_req_fp),
      .req_wdata_i    (nc_req_wdata),
      .req_tag_i      (nc_req_tag),
      .req_idx_i      (nc_req_idx),
      .req_is_atomic_i(nc_req_is_atomic),
      .req_is_sc_i    (nc_req_is_sc),
      .req_amo_op_i   (nc_req_amo_op),
      .req_size_i     (nc_req_size),
      .req_excl_i     (nc_req_excl),
      .l2_req_valid_o (nc_l2_req_v),
      .l2_req_ready_i (nc_l2_req_r),
      .l2_req_type_o  (nc_l2_req_type),
      .l2_req_pa_o    (nc_l2_req_pa),
      .l2_req_id_o    (nc_l2_req_id),
      .l2_req_lock_o  (nc_l2_req_lock),
      .l2_nc_wdata_o  (l2_nc_wdata_o),
      .l2_nc_wstrb_o  (l2_nc_wstrb_o),
      .l2_rsp_valid_i (nc_l2_rsp_v),
      .l2_rsp_id_i    (l2_rsp_id_i),
      .l2_rsp_data_i  (l2_rsp_data_i[63:0]),
      .l2_rsp_err_i   (l2_rsp_err_i),
      .l2_rsp_excl_i  (l2_rsp_excl_i),
      .done_valid_o   (nc_done_v),
      .done_is_store_o(nc_done_store),
      .done_is_fp_o   (nc_done_fp),
      .done_idx_o     (nc_done_idx),
      .done_tag_o     (nc_done_tag),
      .done_data_o    (nc_data),
      .done_err_o     (nc_done_err),
      .done_is_atomic_o(nc_done_atomic),
      .done_is_sc_o   (nc_done_sc),
      .done_new_o     (nc_done_new),
      .done_excl_o    (nc_done_excl),
      .busy_o         (nc_busy)
  );

  // nc 请求多路（M1 load 优先，其次 SQ drain 的 nc store）

