// =============================================================================
// openpif_l1d_mshr.svh — miss/fill/写回/clean 状态机与 L2 端口
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：L2 读 fill 与写回通道、MSHR 状态、clean-all 与 CMO 序列、顺序逻辑
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §15 §9
// @agent-caution fill 与写回互斥；L2 端口拍位与 ack 契约不得改
// =============================================================================
  // ---- L2 读 fill 端口：按项请求 + 按 id 认领响应（`openpif_l1d_l2i.svh` 给
  //   仲裁/认领；本段给端口拼装与被认领项的行字段）-----------------------
  //   一行一个在飞 id：同 {set,tag} 的后续 miss 在 tag 切片里被归并进既有项的
  //   `waiter_vec`（memory.md §6），因此 L2 只会看到"每行一次"请求；L2 的同址
  //   合并把两个等待者 id 一次性回投，恰好都落在同一个项上（两次 `fill_done`）。
  //   id 空间（memory.md §15）：L1D 通道内 0 = posted 写回（core_top `l2_wb_sel`），
  //   1/2 = 核心 NC/PTW，3 = 写完成保留，**4+entry = L1D fill**（4..15）。
  //   L1I 为独立 3-bit 通道，其类号不进入本认领循环。
  assign l2_req_valid_o = l2_req_vld_c;
  assign l2_req_type_o  = 3'(L2_RD_FILL);
  // 行基址 = {PA[39:13], PA[12:6], 6'b0}（64 B 行；tag 低 1 bit 与 set 的 bit12 重叠）
  assign l2_req_pa_o    = {ms_tag_q[l2_req_idx_c][27:1], ms_set_q[l2_req_idx_c], 6'd0};
  assign l2_req_id_o    = l2_req_id_c;
  assign l2_rsp_err_o   = l2_rsp_valid_i && (l2_rsp_err_i != 2'd0) &&
                         l2_rsp_claim_c;

  // 写回通道（既有 `l2_wr_*` posted 口，每拍一个 16 B beat）的两个互斥来源：
  //   - VB 排空（P2 lazy writeback）：`wb_state_q == WB_WR` 时由锁存视图
  //     `vb_dr_buf`/`vb_cnt_*` 供数（P3：排空相位不再依赖实时 `vb_buf`）。
  //   - CLN clean-all（fence.i）：`cln_state_q == CLN_WR`，用 `cln_buf_q`。
  //   VB 优先于 CLN：clean 只在 `!ms_any && !wb_busy && !fill_busy_q` 的静止窗口挑行
  //   （见 mshr.svh 的 CLN_IDLE 装载条件与 tag.svh 的 `cln_line_done`）；捕获中的
  //   槽由 `vb_busy ⊂ mshr_maint` 挡住装载，排空槽由 `ms_any`（槽占用项在排空
  //   完成前未释放）挡住 —— 两域拍级不相交（P2 同口径）。
  assign l2_wr_valid_o = (wb_state_q == WB_WR) || (cln_state_q == CLN_WR);
  /* verilator lint_off UNUSEDSIGNAL */
  // vb_tag[0] = PA[12]，已由 vb_set[6] 携带；行基址只需 tag[27:1]
  // P3：排空槽行身份改读槽项（`vb_idx_r`）—— 视图只管捕获槽（见 decl）。
  assign l2_wr_pa_o    = (wb_state_q == WB_WR)
                         ? ({ms_vb_tag_q[vb_idx_r][27:1], ms_vb_set_q[vb_idx_r], 6'd0}
                              + (PA_W'(wb_cnt_q) << 4))
                         : ({cln_tag_q[27:1], cln_set_q, 6'd0} + (PA_W'(cln_cnt_q) << 4));
  /* verilator lint_on UNUSEDSIGNAL */
  // P3：VB 侧直接读槽项的注册缓冲 `ms_vb_buf_q[vb_idx_r]`（`vb_idx_r` 是排空槽/
  //   接力槽索引 = `ms_vb_q && !ms_vb_cap_q`，见 decl）：排空槽在 WB_WR 期无写入，
  //   逐拍稳定；行身份 PA 同样改读槽项（见上，`vb_idx_r` 取数）。
  assign l2_wr_data_o  = (wb_state_q == WB_WR) ? ms_vb_buf_q[vb_idx_r][wb_cnt_q*128 +: 128]
                                               : cln_buf_q[cln_cnt_q*128 +: 128];

  // ---- 顺序逻辑 -----------------------------------------------------------
  // P3 接力：WB_WR 排空完成拍若槽上有未置捕获位的槽（情形 (b)）或本拍正登记接力槽则接力。
  logic relay_alloc_c;
  logic vb_relay;
  assign relay_alloc_c = (alloc_ld0 || alloc_ld1 || alloc_st) &&
                         victim_dirty && !ms_vb_cap_q[ms_alloc_idx];
  always_comb begin
    vb_relay = 1'b0;
    if (wb_state_q == WB_WR) begin
      for (int e = 0; e < L1D_MSHR_N; e++)
        if (ms_vb_q[e] && !ms_vb_cap_q[e])
          vb_relay = 1'b1;
      vb_relay = vb_relay || relay_alloc_c;
    end
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int l = 0; l < 2; l++) begin
        cmp_vld_q[l]    <= 1'b0;
        cmp_xwin_q[l]   <= 1'b0;
        cmp_pa_q[l]     <= '0;
        cmp_off_q[l]    <= '0;
        cmp_nbytes_q[l] <= '0;
        m1_vld_q[l]     <= 1'b0;
        m1_hit_q[l]     <= 1'b0;
        m1_full_q[l]    <= 1'b0;
        m1_xwin_q[l]    <= 1'b0;
        m1_off_q[l]     <= '0;
        m1_nbytes_q[l]  <= '0;
      end
      for (int s = 0; s < L1D_SETS; s++) begin
        victim_q[s] <= '0;
      end
      cmp_both_q    <= 1'b0;
      cmp_st_q      <= 1'b0;
      cmp_st_pa_q   <= '0;
      cmp_st_data_q <= '0;
      cmp_st_be_q   <= '0;
      // fence.i clean-all
      cln_state_q   <= CLN_IDLE;
      cln_line_taken_q <= 1'b0;
      line_settle_q <= 2'd0;
      cln_set_q     <= '0;
      cln_way_q     <= '0;
      cln_tag_q     <= '0;
      cln_cnt_q     <= '0;
      cln_buf_q     <= '0;
      cln_settle_q  <= '0;
      for (int cs = 0; cs < L1D_SETS; cs++) begin
        for (int cw = 0; cw < L1D_WAYS_L; cw++) begin
          dirty_q[cs][cw] <= 1'b0;
        end
      end
      // PTW probe
      pb_st_q       <= PB_IDLE;
      cmp_ptw_q     <= 1'b0;
      cmp_ptw_pa_q  <= '0;
      ptw_set_q     <= '0;
      ptw_way_q     <= '0;
      ptw_word_q    <= '0;
      ptw_hi_q      <= 1'b0;
      ptw_dat_vld_q <= 1'b0;
      st_done_d     <= 1'b0;
      st_miss_d     <= 1'b0;
      st_wr_valid_q <= 1'b0;
      st_wr_addr_q  <= '0;
      st_wr_data_q  <= '0;
      st_pend_q     <= 1'b0;
      st_pend_set_q <= '0;
      st_pend_way_q <= '0;
      st_pend_word_q<= '0;
      st_pend_data_q<= '0;
      st_pend_be_q  <= '0;
      st_pend_tag_q <= '0;
      scrub_vld_q   <= 1'b0;
      scrub_addr_q  <= '0;
      scrub_data_q  <= '0;
      poison_vld_q  <= 1'b0;
      poison_set_q  <= '0;
      poison_way_q  <= '0;
      dat_rd_en_q   <= '0;
      dat_rd_addr_q[0] <= '0;
      dat_rd_addr_q[1] <= '0;
      dat_rd_way_q[0]  <= '0;
      dat_rd_way_q[1]  <= '0;
      dat_a_sw_q       <= '0;
      dat_a_en_b       <= 1'b0;
      for (int e = 0; e < L1D_MSHR_N; e++) begin
        ms_valid_q[e]      <= 1'b0;
        ms_id_q[e]         <= '0;
        ms_set_q[e]        <= '0;
        ms_tag_q[e]        <= '0;
        ms_way_q[e]        <= '0;
        ms_dirty_q[e]      <= 1'b0;
        ms_sent_q[e]       <= 1'b0;
        ms_waiter_vec_q[e] <= '0;
        // reset 清全部 VB 字段（运行期 fill 只清 ms_valid，ms_vb_q 保留到排空完成）。
        ms_vb_q[e] <= 1'b0; ms_vb_set_q[e] <= '0; ms_vb_way_q[e] <= '0;
        ms_vb_tag_q[e] <= '0; ms_vb_buf_q[e] <= '0; ms_vb_cap_q[e] <= 1'b0;
      end
      ms_amo_lock_q        <= '0;
      l2_req_id_q          <= '0;
      l2_req_pending       <= 1'b0;
      m1_line_id_q[0]      <= '0;
      m1_line_id_q[1]      <= '0;
      fill_id_active       <= 4'd0;
      fill_id_q            <= 4'd0;
      ms_fill_idx          <= '0;
      fill_busy_q          <= 1'b0;
      fill_cnt_q           <= '0;
      fill_buf_q           <= '0;
      wb_state_q           <= WB_IDLE;
      wb_cnt_q             <= '0;
      wb_done_valid_q      <= 1'b0;
      wb_done_set_q        <= '0;
      wb_done_way_q        <= '0;
      wb_done_tag_q        <= '0;
    end else begin
      // A -> B：tag 口握手拍
      for (int l = 0; l < 2; l++) begin
        cmp_vld_q[l]    <= ld_req_valid_i[l] && ((l == 0) ? grant0 : grant1);
        cmp_xwin_q[l]   <= (l == 0) ? xwin0 : xwin1;
        cmp_pa_q[l]     <= ld_req_pa_i[l];
        cmp_off_q[l]    <= ld_req_off_i[l];
        cmp_nbytes_q[l] <= ld_req_nbytes_i[l];
      end
      cmp_both_q    <= grant_both;
      cmp_st_q      <= grant_st;
      cmp_st_pa_q   <= st_pa_i;
      cmp_st_data_q <= st_data_i;
      cmp_st_be_q   <= st_be_i;

      // ---- PTW probe 流水 ------------------------------------------------
      // A -> 比较拍：受理（拿到 tag 口）后下一拍照 tag_corr_data 比较
      cmp_ptw_q    <= grant_ptw;
      cmp_ptw_pa_q <= probe_req_pa_i;
      // 比较拍：锁存命中/way/word/8 B 选择；命中则转到"等读口"
      if (cmp_ptw_q) begin
        ptw_set_q   <= cmp_ptw_pa_q[SET_W+5:6];
        ptw_way_q   <= way_ptw;
        ptw_word_q  <= cmp_ptw_pa_q[5:4];
        ptw_hi_q    <= cmp_ptw_pa_q[3];
        pb_st_q     <= hit_any_ptw ? PB_RD : PB_IDLE;
      end
      // 数据读口拿到（`ptw_dat_go`）：下一拍 `dat_rd_corr_m[1]` 就是该 16 B 字
      ptw_dat_vld_q <= ptw_dat_go;
      if (ptw_dat_go) pb_st_q <= PB_IDLE;

      // B -> C：读数据级
      for (int l = 0; l < 2; l++) begin
        m1_vld_q[l]    <= cmp_vld_q[l];
        m1_hit_q[l]    <= (l == 0) ? hit_any0 : hit_any1;
        m1_xwin_q[l]   <= cmp_xwin_q[l];
        m1_off_q[l]    <= cmp_off_q[l];
        m1_nbytes_q[l] <= cmp_nbytes_q[l];
        m1_full_q[l]   <= (l == 0) ? (miss_req0 && !alloc_ld0)
                                   : (miss_req1 && !alloc_ld1);
        // miss 行的 MSHR 项 id（LQ `wait_id` 用）：分配项或归并项的项地址
        //   （与 `fill_done_id` 的 `fill_id_q` 同一口径 = 项地址），无项 = 0。
        m1_line_id_q[l] <= (l == 0)
            ? (alloc_ld0 ? ms_alloc_idx : (merge_hit0 ? merge_idx0 : (set_busy0 ? set_conf_idx0 : '0)))
            : (alloc_ld1 ? ms_alloc_idx : (merge_hit1 ? merge_idx1 : (set_busy1 ? set_conf_idx1 : '0)));
      end

      // store 结果脉冲：每个被接受的写请求恰好回一个 done 或 miss。
      //   命中且拿到读口 -> C 级合并写 -> done；
      //   命中但读口被占 / 被 fill 抢占 / 行缺失（含已分配 fill）-> miss，由 SQ 重试。
      // 行缺失一律报 miss（不能因为"已分配 fill"就沉默，否则调用方无法区分
      // "在途"和"已消费未写"，单笔在途的 drain 会永久挂住）。
      st_done_d <= st_pend_wr;
      // `st_wb_conflict_wr`：命中的 way 正被在飞 fill 替换。只报 miss 让 SQ 重试，
      // 不走分配（该 way 的 tag 仍是旧行，分配会二次 fill 撞 tag/way）。
      st_miss_d <= miss_req_st || st_wb_conflict_wr ||
                   (st_hit_wr && !st_rmw_go) || st_pend_cancel;
      // 把本拍真正写进阵列的整字（RMW 合并结果）带到下一拍：同字的 load 响应在
      // 那一拍用它替换读回值（WR_BYPASS=0 的读口这一拍读到的是写前内容）。
      st_wr_valid_q <= st_pend_wr;
      if (st_pend_wr) begin
        st_wr_addr_q <= {st_pend_set_q, st_pend_way_q, st_pend_word_q};
        st_wr_data_q <= st_merge;
      end
      // 第二级（迟一拍）：FASTHIT 的 port0 读在 A 级发出，C 级响应时要用它补上
      //   "A 级读与写同沿" 读到写前值的那一笔（见 openpif_l1d_data.svh 的
      //   dat_rd_corr_m 第二级旁路）。
      st_wr2_valid_q <= st_wr_valid_q;
      if (st_wr_valid_q) begin
        st_wr2_addr_q <= st_wr_addr_q;
        st_wr2_data_q <= st_wr_data_q;
      end

      // ---- SEC-DED ------------------------------------------------------
      // store：B 级读回旧字后进 C 级合并写（st_pend_q 只有 1 项，天然互斥）
      if (st_rmw_go) begin
        st_pend_q      <= 1'b1;
        st_pend_set_q  <= cmp_st_pa_q[SET_W+5:6];
        st_pend_way_q  <= way_st;
        st_pend_word_q <= cmp_st_pa_q[5:4];
        st_pend_data_q <= cmp_st_data_q;
        st_pend_be_q   <= cmp_st_be_q;
        st_pend_tag_q  <= tag_corr_data[way_st][31:4];
      end else if (st_pend_wr || st_pend_cancel) begin
        st_pend_q <= 1'b0;
      end

      // 读口地址/使能流水（scrub/poison 定位用，与 SRAM 1 拍读延迟对齐）
      dat_rd_en_q[0]   <= FASTHIT ? dat_a_en_b : dat_rd_ren[0];
      dat_rd_en_q[1]   <= dat_rd_ren[1];
      dat_rd_addr_q[0] <= FASTHIT ? {dat_a_sw_q[8:2], way0, dat_a_sw_q[1:0]}
                                  : dat_rd_addr_b[0];
      dat_rd_addr_q[1] <= dat_rd_addr_b[1];
      dat_rd_way_q[0]  <= dat_rd_way_b0;
      dat_rd_way_q[1]  <= dat_rd_way_b1;
      dat_a_sw_q       <= dat_rd_a_addr;
      dat_a_en_b       <= dat_rd_a_en;

      // 1 bit 纠正写回：每拍最多一项，优先读口 0
      if (scrub_go) begin
        scrub_vld_q <= 1'b0;
      end
      if (dat_rd_en_q[0] && (|dat_port_corr_f[0]) && !(|dat_port_unc_f[0])) begin
        scrub_vld_q  <= 1'b1;
        scrub_addr_q <= dat_rd_addr_q[0];
        scrub_data_q <= dat_rd_corr[0];
      end else if (dat_rd_en_q[1] && (|dat_port_corr_f[1]) && !(|dat_port_unc_f[1])) begin
        scrub_vld_q  <= 1'b1;
        scrub_addr_q <= dat_rd_addr_q[1];
        scrub_data_q <= dat_rd_corr[1];
      end

      // 2 bit 错：poison 该 way（INVALID + 下次命中变 miss refill）
      if (poison_go) begin
        poison_vld_q <= 1'b0;
      end
      if ((m1_vld_q[0] && m1_hit_q[0] && rsp_unc_lane[0]) ||
          (m1_vld_q[1] && m1_hit_q[1] && rsp_unc_lane[1])) begin
        poison_vld_q <= 1'b1;
        poison_set_q <= dat_port_unc[0] ? dat_rd_addr_q[0][11:5]
                                        : dat_rd_addr_q[1][11:5];
        poison_way_q <= dat_port_unc[0] ? dat_rd_addr_q[0][4:2]
                                        : dat_rd_addr_q[1][4:2];
      end

      // ---- miss 分配 / 归并（memory.md §6：一项 = 一行在飞 fill）----------
      //   `alloc_*`：分配新项（最低空闲位，id = `L1I_ID_BASE + 4 + entry`，即 4..15；
      //   L2 响应按 id **精确认领**（`l2_rsp_id_i == ms_id_q[e]`，非 bit3 编码））；
      //   `merge_hit*`：同 {set,tag} 已有在飞项 ⇒ 挂 `waiter_vec`（`m1_full` 由
      //   L1D 在 C 级按"无空闲项或已有本行在飞"上报，LQ 用 `wait_id` 等同一 id）；
      //   `amo_lock`：目标行在飞的 AMO 锁（fill 完成前不改写该行）。
      for (int e = 0; e < L1D_MSHR_N; e++) begin
        if ((alloc_ld0 || alloc_ld1 || alloc_st) && (MSHR_W'(e) == ms_alloc_idx)) begin
          ms_valid_q[e] <= 1'b1;
          ms_id_q[e]    <= 4'(L1I_ID_BASE + 4) + 4'(e);
          ms_set_q[e]   <= miss_set_sel;
          ms_tag_q[e]   <= miss_tag_sel;
          ms_way_q[e]   <= miss_way_sel;
          ms_dirty_q[e] <= victim_dirty;
          ms_sent_q[e]  <= 1'b0;
          // P2/P3：victim buffer 身份登记在分配它的 MSHR 项（`ms_vb_q` 槽位；fill 释项
          //   不清）。(a) 非排空相位 ⇒ 常规捕获；(b) 正在排空 ⇒ 作接力槽，不打断上一槽。
          ms_vb_q[e]    <= victim_dirty;
          if (victim_dirty) begin
            ms_vb_set_q[e] <= miss_set_sel;
            ms_vb_way_q[e] <= miss_way_sel;
            ms_vb_tag_q[e] <= tag_corr_data[miss_way_sel][31:4];
            ms_vb_buf_q[e] <= '0;   // 本项的 64 B 捕获缓冲清零
            if (wb_state_q != WB_WR) begin
              // (a) 常规捕获启动；(b) `wb_state_q == WB_WR` ⇒ 接力槽，捕获位/状态机
              //     由 `vb_wr` 接力分支接管（排空完成拍清排空槽 + 置本槽捕获位）。
              ms_vb_cap_q[e] <= 1'b1;
              wb_state_q     <= WB_PRE;
              wb_cnt_q       <= '0;
            end
          end
        end else if (amo_lock_enq[0] && (MSHR_W'(e) == amo_lock_enq_idx[0])) begin
          ms_waiter_vec_q[e][sq_dr_i] <= 1'b1;
        end else if (amo_lock_enq[1] && (MSHR_W'(e) == amo_lock_enq_idx[1])) begin
          ms_waiter_vec_q[e][sq_dr_i] <= 1'b1;
        end else if (sq_dr_i != '0 && (MSHR_W'(e) == 4'(sq_dr_i))) begin
          ms_waiter_vec_q[e][sq_dr_i] <= 1'b1;
        end
      end
      // AMO lock：目标行已有在飞 MSHR（`l2_req_id` 之外无新分配）时按项挂上。
      //   AMO 的目标行 = 本拍 store 比较的行（`cmp_st_pa_q`/`tag_cmp_st`）；
      //   在飞项按 {set, tag} CAM 匹配（与 store 的 `merge_hit_st` 同一比较）。
      amo_lock_gnt_c = amo_lock_req_i && ms_any;
      amo_lock_idx_c = '0;
      if (amo_lock_req_i) begin
        for (int e = 0; e < L1D_MSHR_N; e++) begin
          if (ms_valid_q[e] && (ms_set_q[e] == cmp_st_pa_q[SET_W+5:6]) &&
              (ms_tag_q[e] == tag_cmp_st)) begin
            amo_lock_idx_c = MSHR_W'(e);
          end
        end
      end
      if (amo_lock_gnt_c) begin
        ms_amo_lock_q[amo_lock_idx_c] <= 1'b1;
      end

      // L2 读请求握手：被挑出的项置 sent（id 即该行在飞 id）
      if (l2_req_vld_c && l2_req_ready_i) begin
        ms_sent_q[l2_req_idx_c] <= 1'b1;
        l2_req_id_q             <= l2_req_id_c;
        l2_req_pending          <= 1'b1;
      end

      // L2 fill 响应：按 id 认领回本项，锁存整行，起 4 拍写阵列
      if (l2_rsp_claim_c) begin
        fill_buf_q  <= l2_rsp_data_i;
        fill_cnt_q  <= '0;
        fill_busy_q <= 1'b1;
        ms_fill_idx <= l2_rsp_idx_c;
        fill_id_q   <= l2_rsp_idx_c;
        l2_req_pending <= 1'b0;
      end

      // fill 推进：最后一拍（tag 写完）释放本项与其 waiter 锁。
      //   P2：`ms_vb_q` **不清** —— 该项的 victim buffer 一直存活到 VB 排空结束
      //   （排空完成拍清），因此 fill 期间/之后新行安装与旧 victim 排空并行。
      if (fill_busy_q) begin
        if (fill_cnt_q == 2'd3) begin
          fill_busy_q     <= 1'b0;
          ms_valid_q[ms_fill_idx]     <= 1'b0;
          ms_waiter_vec_q[ms_fill_idx] <= '0;
          ms_amo_lock_q[ms_fill_idx]  <= 1'b0;
        end else begin
          fill_cnt_q <= fill_cnt_q + 2'd1;
        end
      end
      // ---- P2/P3：victim buffer 排空 FSM（挂在 MSHR 项上，后台跑）----------
      //   WB_PRE  → 启动（分配拍已置捕获位）：下一拍起 WB_RD 用读口 1 读 victim
      //             行 4 拍（T15 捕获拍由 tag.svh 以 `wb_cnt_q >= 1` 挡 store tag 口）。
      //   WB_RD   → 4 拍捕获（I-212 同字旁路保留：`dat_rd_corr_m[1]` 已含同拍
      //             store 的 RMW 合并字与 ECC 纠正；T15 同行 store 在此并入）。
      //   WB_WR   → 4 拍沿既有 `l2_wr_*` posted 口排空（锁存视图 `vb_dr_buf`，
      //             core_top 按 `pa[4]` 补 16 B 半区掩码）。排空**不阻塞 store**：
      //             `grant_st`/`gnt_nv1` 只看捕获相位（`wb_busy`），排空只计入
      //             `mshr_maint` 的 `vb_busy`；新 miss 可在排空期间分配并接力第二槽。
      //   完成拍 → 登记 `wb_done_*` 行身份（store 重试口径，行身份取排空槽项
      //             `vb_idx_r`）并释放槽；若槽上有第二槽等接力（`vb_relay`，情形 (b)
      //             alloc 重登记），则不清槽、置其捕获位，下一拍 WB_PRE 捕获它。
      if (wb_state_q == WB_PRE) begin
        wb_state_q <= WB_RD;
      end else if (wb_state_q == WB_RD) begin
        if (wb_cnt_q >= 3'd1) begin
          // I-212：victim 写回的读与同拍 store 的阵列写可能同址（miss 分配的同拍
          //   store 拿 tag 口 -> 下一拍 RMW -> 再下一拍写，正好落在 WB_RD 的第 1 拍）。
          //   阵列 WR_BYPASS=0 ⇒ 裸读口拿到写前数据，直接把 store 的字节从写回里
          //   抹掉（par-ver 1B NUL store 丢写现场）。用与 load 响应同源的
          //   `dat_rd_corr_m`：地址等于 `st_wr_addr_q` 时整体替换为 RMW 合并字，
          //   顺带拿到 ECC 纠正后的数据。捕获落进本项的 `ms_vb_buf_q`（P2）。
          ms_vb_buf_q[vb_idx][(32'(wb_cnt_q) - 32'd1) * 128 +: 128] <= dat_rd_corr_m[1];
        end
        // 同行的 store 在 WB_RD 期间被接受（T15 NUL store）：其字节必须进入写回
        //   缓冲，否则零写只落在即将退休的行上、WB 仍带走旧值，回填后又是旧值
        //  （canary：WB 旧值 → store 命中同 way → 同 PA 回填旧值）。WB_WR 期间的
        // 同行 store 已在 tag 侧按 miss 上报（`st_wb_conflict_wr`），由 SQ 重试。
        if (st_pend_wr && (st_pend_set_q == vb_set) &&
            (st_pend_tag_q == vb_tag))
          ms_vb_buf_q[vb_idx][9'(st_pend_word_q)] <= st_merge;
        if (wb_cnt_q == 3'd4) begin
          wb_state_q <= WB_WR;
          wb_cnt_q   <= '0;
        end else begin
          wb_cnt_q <= wb_cnt_q + 3'd1;
        end
      end else if (wb_state_q == WB_WR) begin
        if (l2_wr_ready_i) begin
          if (wb_cnt_q == 3'd3) begin
            // 排空完成拍：行身份登记给 `st_wb_conflict_wr`（store 重试口径），
            //   行身份取排空槽项（`vb_idx_r` —— 视图只管捕获槽，排空槽不进视图）。
            wb_done_valid_q <= 1'b1;
            wb_done_set_q   <= ms_vb_set_q[vb_idx_r];
            wb_done_way_q   <= ms_vb_way_q[vb_idx_r];
            wb_done_tag_q   <= ms_vb_tag_q[vb_idx_r];
            if (vb_relay) begin
             // 接力：清掉排空槽 `vb_idx_r`，给接力槽（含本拍 NB 登记的 `ms_alloc_idx`）
             //   置捕获位，下拍 WB_PRE 起捕获。
             wb_state_q <= WB_PRE;
             wb_cnt_q   <= '0;
             for (int e = 0; e < L1D_MSHR_N; e++) begin
               if (MSHR_W'(e) == vb_idx_r) begin
                 ms_vb_q[e]     <= 1'b0;
                 ms_vb_cap_q[e] <= 1'b0;
               end else if (ms_vb_q[e] && !ms_vb_cap_q[e])
                 ms_vb_cap_q[e] <= 1'b1;
             end
             if (relay_alloc_c && (MSHR_W'(ms_alloc_idx) != vb_idx_r))
               ms_vb_cap_q[ms_alloc_idx] <= 1'b1;
          end else begin
            wb_state_q <= WB_IDLE;   // 无接力：清排空槽 `vb_idx_r`
            wb_cnt_q   <= '0;
            for (int e = 0; e < L1D_MSHR_N; e++)
              if (ms_vb_q[e] && (MSHR_W'(e) == vb_idx_r)) begin
                ms_vb_q[e]     <= 1'b0;
                ms_vb_cap_q[e] <= 1'b0;
              end
          end
          end else begin
            wb_cnt_q <= wb_cnt_q + 3'd1;
          end
        end
      end else if (wb_state_q == WB_IDLE && vb_v) begin
        // P3 兜底：捕获位在槽上而 FSM 已回 IDLE（两槽同挂捕获位，完成拍只清排空槽，
        //   余下捕获槽把 `vb_way_r` 钉在自己 way 上令同 way fill 发不出 L2 请求）。
        wb_state_q <= WB_PRE;   // IDLE 见捕获槽即重启捕获到清槽（幂等）
        wb_cnt_q   <= '0;
      end

      // ---- fence.i clean-all：把全部脏行写回 L2 并排空 -------------------
      //   每行：TAG（取 tag）→ TAGW → RD（4 × 16 B 读）→ WR（4 × 16 B beat）。
      if (cln_req_any && !dirty_any_o && (cln_state_q == CLN_IDLE)) begin
        // L2 消费余量：最后一笔写回被 L2 接收后再留 4 拍，保证 fence.i 之后
        // L1I 的回填一定看到新数据（依赖 L2 保持同地址 WR 先于后续 RD 的次序）。
        if (cln_settle_q != 2'd3) cln_settle_q <= cln_settle_q + 2'd1;
      end else begin
        cln_settle_q <= '0;
      end

      // I-595：单行 clean 的 L2 消费余量（口径同上 —— 写回完成后、引擎撤 req
      //   前计满 4 拍，cln_line_done 才拉高；紧随的 CIU 按行 clean 排在写回后）。
      if (cln_line_req && (cln_state_q == CLN_IDLE) &&
          !dirty_q[cln_line_set][cln_line_way] && !wb_busy) begin
        if (line_settle_q != 2'd3) line_settle_q <= line_settle_q + 2'd1;
      end else begin
        line_settle_q <= '0;
      end
      // req 撤销后放开装载闸（下一次单行 clean 可重新被 CLN 装载）
      if (!cln_line_req) cln_line_taken_q <= 1'b0;

      case (cln_state_q)
        CLN_IDLE: begin
          // I-595：单行 clean 请求（优先于位图扫描；两者分属不同序列化指令，
          //   实际互斥）。line 模式固定 set/way；行不脏时 `cln_line_done` 组合
          //   电平在 settle 满后直接为 1（引擎见到即撤 req），脏行走
          //   TAG→TAGW→RD→WR 后回 IDLE 且脏位已清 ⇒ done 电平拉高
          //   （见 cln_line_done 的 assign）。
          if (cln_line_req && !cln_line_taken_q) begin
            // I-595：单行 clean 装载一次；done 电平窗口（写回完成后、引擎撤
            //   req 前的 settle 期）`cln_line_req` 仍为 1，`cln_line_taken_q`
            //   挡住重复装载（否则对已写回的净行再跑一遍 TAG→RD→WR）。
            cln_line_taken_q <= 1'b1;
            cln_set_q        <= cln_line_set;
            cln_way_q        <= cln_line_way;
            cln_cnt_q        <= '0;
            cln_state_q      <= CLN_TAG;
          end else if (cln_req_any && cln_sel_vld && !wb_busy && !fill_busy_q &&
              !ms_any) begin
            cln_set_q   <= cln_sel_set;
            cln_way_q   <= cln_sel_way;
            cln_cnt_q   <= '0;
            cln_state_q <= CLN_TAG;
          end
        end
        CLN_TAG: begin
          if (cln_tag_gnt) cln_state_q <= CLN_TAGW;
        end
        CLN_TAGW: begin
          // tag 阵列输出在本拍有效（上一拍发起的读）
          cln_tag_q   <= tag_corr_data[cln_way_q][31:4];
          cln_cnt_q   <= '0;            // 第 0 个 16 B 字的读在本拍发出
          cln_state_q <= CLN_RD;
        end
        CLN_RD: begin
          if (cln_cnt_q >= 3'd1) begin
            // 上一拍读回的整字（已纠正）进缓冲
            cln_buf_q[(32'(cln_cnt_q) - 32'd1) * 128 +: 128] <= dat_rd_corr[1];
          end
          if (cln_cnt_q == 3'd4) begin
            cln_cnt_q   <= '0;
            cln_state_q <= CLN_WR;
          end else begin
            cln_cnt_q <= cln_cnt_q + 3'd1;
          end
        end
        CLN_WR: begin
          if (l2_wr_ready_i) begin
            if (cln_cnt_q == 3'd3) begin
              dirty_q[cln_set_q][cln_way_q] <= 1'b0;   // 该行已写回，清脏位
              cln_cnt_q   <= '0;
              cln_state_q <= CLN_IDLE;
            end else begin
              cln_cnt_q <= cln_cnt_q + 3'd1;
            end
          end
        end
        default: cln_state_q <= CLN_IDLE;
      endcase

      // ---- CustCmo 整表维护：序列状态机在 u_l1d_inval_all 里 -------------

      // 脏位图与 tag 写同源（放在 clean 之后：真出现同拍写同一行时以 tag 写为准）
      if (inval_wr_valid) begin
        // 整 set 无效化：该 set 的全部 way 清脏位（与 tag 写同拍、同源）
        for (int w = 0; w < L1D_WAYS_L; w++) begin
          dirty_q[inval_wr_set][w] <= 1'b0;
        end
      end else if (line_inval_en) begin
        // I-595：按行 invalidate——只清命中 way 的脏位
        dirty_q[line_inval_set][line_inval_way] <= 1'b0;
      end else if (tag_wr_valid) begin
        dirty_q[tag_wr_set][tag_wr_way] <= tag_wr_word[1] &&
                                           (tag_wr_word[3:2] != L1D_ST_INVALID);
      end

      // victim 指针推进：命中/填充后指向下一个 way（3 bit 轮转）
      for (int l = 0; l < 2; l++) begin
        if (cmp_vld_q[l] && ((l == 0) ? hit_any0 : hit_any1)) begin
          victim_q[cmp_pa_q[l][SET_W+5:6]] <= ((l == 0) ? way0 : way1) + WAY_W'(1);
        end
      end
      if (st_hit_wr) begin
        victim_q[cmp_st_pa_q[SET_W+5:6]] <= way_st + WAY_W'(1);
      end
      if (fill_done_pulse) begin
        victim_q[ms_set_q[ms_fill_idx]] <= ms_way_q[ms_fill_idx] + WAY_W'(1);
      end
    end
  end

`ifndef SYNTHESIS
  // I-212 可失败断言：victim 写回读与同拍 store 阵列写同址时，写回缓冲必须拿到
  //   RMW 合并后的字。把上面写回捕获改回裸读口（`dat_rd_data[1]`）会在这里打停：
  //   WR_BYPASS=0 的阵列在写沿读回写前数据 ⇒ store 的字节随 victim 逐出一起丢失。
  logic         wb_col_v_q;
  logic [1:0]   wb_col_i_q;
  logic [127:0] wb_col_exp_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wb_col_v_q   <= 1'b0;
      wb_col_i_q   <= '0;
      wb_col_exp_q <= '0;
    end else begin
      wb_col_v_q   <= (wb_state_q == WB_RD) && (wb_cnt_q >= 3'd1) &&
                      (wb_cnt_q <= 3'd4) && dat_rd_en_q[1] && st_wr_valid_q &&
                      (dat_rd_addr_q[1] == st_wr_addr_q);
      wb_col_i_q   <= 2'(32'(wb_cnt_q) - 32'd1);
      wb_col_exp_q <= st_wr_data_q;
      // P2：捕获缓冲已从 `wb_buf_q` 迁到本项的 `ms_vb_buf_q`（`vb_idx` 是分配拍
      //   起该项在视图里的索引，捕获期不变）。
      if (wb_col_v_q &&
          (ms_vb_buf_q[vb_idx][(32'(wb_col_i_q) * 128) +: 128] != wb_col_exp_q))
        $error("l1d: victim writeback lost a same-cycle store write (set=%0d way=%0d word=%0d exp=%032x got=%032x)",
               st_wr_addr_q[11:5], st_wr_addr_q[4:2], st_wr_addr_q[1:0],
               wb_col_exp_q, ms_vb_buf_q[vb_idx][(32'(wb_col_i_q) * 128) +: 128]);
    end
  end
`endif
