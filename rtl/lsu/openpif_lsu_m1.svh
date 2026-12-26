// =============================================================================
// openpif_lsu_m1.svh — L1D tag 口与 M1 完成/异常
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：L1D tag 口请求（I1 发/A 级）、M1 数据选择/完成/重放/异常、LR/SC reservation
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §4 §8 §9
// @agent-caution 请求在 I1、比较 E1、数据 M1；拍位固定，重排会丢 rsp（I-14）
// =============================================================================
  // =====================================================================
  // L1D tag 口请求（I-14：在 **I1** 拍发出，A 级 = I1、B 级 = E1、C 级 = M1）
  //   `ld_req_v` 由预仲裁 op（`i1_op`）决定，因此与授权无环；授权 `ld_gnt_ok`
  //   回头决定本拍是否真的受理（`issue_ready`/`amo_go`/`rpl_go`）。
  // =====================================================================
  // RVV S3：`vec_blk` 期间不向 L1D 发标量读请求（含尚未受理的重放候选），
  //   否则向量引擎抢不到读口/写口，且迟到响应会与组响应同拍。默认档恒 0。
  assign ld_req_v[0] = src_pre_v[0] && i1_op[0].is_load && !i1_op[0].fault &&
                       !i1_op[0].nc && !vec_blk;
  assign ld_req_v[1] = src_pre_v[1] && i1_op[1].is_load && !i1_op[1].fault &&
                       !i1_op[1].nc && !vec_blk;
  assign ld_gnt_ok[0] = !ld_req_v[0] || ld_req_r[0];
  assign ld_gnt_ok[1] = !ld_req_v[1] || ld_req_r[1];

  // E1：只剩 store forwarding CAM（与 L1D 的 B 级 tag 比较/数据读同拍）。
  // I-14 / I-16：**无请求的 lane 必须把载荷清零**。`i1_op`/`cand` 的字段来自 IQ
  //   阵列读（选中槽之外的读地址恒 0，未初始化槽在 4 态下是 X），若直接送进 L1D，
  //   `set0/set1/xwin0/xwin1` 的比较会得到 X ⇒ `ld_req_ready_o` X ⇒ `ld_gnt_ok` X
  //   ⇒ `issue_ready_o` X ⇒ IQ 的 pop 变 X（VCS 实测 didt_wfi_novec `crt0 __fail`：
  //   IQ pop 抖动导致重复/漏发，FP 表数据被写坏，FCAL_CHECK 的 12 条 feq.d 全假）。
  //   二态仿真看不出（X 被当 0），只有 4 态仿真能抓；清零后该路径与 valid 无关。
  assign ld_req_pa[0]    = ld_req_v[0] ? i1_op[0].pa     : '0;
  assign ld_req_pa[1]    = ld_req_v[1] ? i1_op[1].pa     : '0;
  assign ld_req_off[0]   = ld_req_v[0] ? i1_op[0].off    : '0;
  assign ld_req_off[1]   = ld_req_v[1] ? i1_op[1].off    : '0;
  assign ld_req_nbytes[0]= ld_req_v[0] ? i1_op[0].nbytes : '0;
  assign ld_req_nbytes[1]= ld_req_v[1] ? i1_op[1].nbytes : '0;

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      e1_hold[l] = 1'b0;
      if (e1_vld[l]) begin
        // load 不在 E1 停：tag 口未授予时改由 I1 的 `issue_ready` 挡住受理（I-14）。
        if (op_e1[l].nc && nc_busy) begin
          e1_hold[l] = 1'b1;   // 旁路通路忙（单笔在途）
        end
      end
      e1_go[l] = e1_vld[l] && !e1_hold[l];
    end
  end

  // flush 拍各级"年轻项"判定（只对有效项有意义；i1_op 在 i1_vld=0 时是 issue 输入，
  // 其 tag 不可信）。flush 一拍脉冲：被判定项既不推进也不完成。
  //   load 额外跟随 LQ 的**本拍清槽**（`lq_fl_vec`）：槽被清与 op 被杀的判据必须
  //   同拍、同源。旧实现只比 rob_tag，在索引复用/世代分叉时与 LQ 的 flush 判据
  //   分叉，实测出现"槽已清、下一拍 E2/M1 op 仍正常完成 → complete idx not allocated"。
  //   i1 上的新发射还没有 LQ 项（lq_idx 只是本拍要分配的号），只有 replay 才跟随。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      fl_kill_i1[l] = (flush_valid_i && i1_vld[l] &&
                       lsu_tag_younger(i1_op[l].rob_tag, flush_tag_i)) ||
                      (i1_vld[l] && i1_op[l].is_replay && i1_op[l].is_load &&
                       !i1_op[l].amo_rd && lq_fl_vec[i1_op[l].lq_idx]);
      fl_kill_e1[l] = (flush_valid_i && e1_vld[l] &&
                       lsu_tag_younger(op_e1[l].rob_tag, flush_tag_i)) ||
                      (e1_vld[l] && op_e1[l].is_load && !op_e1[l].amo_rd &&
                       lq_fl_vec[op_e1[l].lq_idx]);
      fl_kill_m1[l] = (flush_valid_i && m1_vld[l] &&
                       lsu_tag_younger(op_m1[l].rob_tag, flush_tag_i)) ||
                      (m1_vld[l] && op_m1[l].is_load && !op_m1[l].amo_rd &&
                       lq_fl_vec[op_m1[l].lq_idx]);
    end
  end

  // LQ 槽有效性作为唯一的"生死"权威：load（含 LR）在 E1/M1 任一级，只要它的
  // LQ 槽当前无效（被 flush 清掉或已释放），就不得推进/完成——不依赖 op 与 LQ
  // 两侧的 tag 比较是否一致。AMO 的读旧值拍没有 LQ 项（`amo_rd`），不参与。
  // I-98：M1（完成/写回的唯一出口）改用**属主（代）检查**：槽有效但已被新一代
  //   复用（tag 不同）时同样判死，否则旧 op 会把完成打到新项上、并用旧代 preg 写 PRF。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      slot_dead_e1[l] = e1_vld[l] && op_e1[l].is_load && !op_e1[l].amo_rd &&
                        !lq_vld_vec[op_e1[l].lq_idx];
      slot_dead_m1[l] = m1_vld[l] && op_m1[l].is_load && !op_m1[l].amo_rd &&
                        !lq_own_chk_ok[l];
    end
    // ncwb 保持项：属主仍是这条 nc load 才能播出（否则丢弃，见时钟块）
    lq_own_chk_valid[2] = ncwb_vld_q;
    lq_own_chk_idx[2]   = ncwb_idx_q;
    lq_own_chk_tag[2]   = ncwb_tag_q;
    for (int l = 0; l < LANES; l++) begin
      lq_own_chk_valid[l] = m1_vld[l] && op_m1[l].is_load && !op_m1[l].amo_rd;
      lq_own_chk_idx[l]   = op_m1[l].lq_idx;
      lq_own_chk_tag[l]   = op_m1[l].rob_tag;
    end
  end

  // ---- I-110：成对 load 的"低半已读回"状态（按 LQ 索引）---------------------
  //   `pair_hi_q[i] = 1` ⇔ LQ 项 i 是一条成对 load，且低半已经写进 preg1。置位时
  //   同时请求重发（`m1_rset`），下一次重发在 I1 被改写成高半（VA+8、preg2）。
  //   生命周期：LQ 分配清零（新项从第一遍开始）、LQ 冲刷清零、第二遍完成清零。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      pair_hi_q <= '0;
    end else begin
      for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++)
        if (lq_fl_vec[i]) pair_hi_q[i] <= 1'b0;
      for (int l = 0; l < LANES; l++)
        if (lq_av[l]) pair_hi_q[issue_lq_idx_i[l]] <= 1'b0;
      for (int l = 0; l < LANES; l++)
        if (pair_set_m1[l]) pair_hi_q[op_m1[l].lq_idx] <= 1'b1;
      // I-110：成对 load 的低半在 nc 通路上完成（ncwb 播出）时同样置位，并在
      // 同一拍用第 3 个重发口把该项重新排入队列（读高半）。
      if (pair_nc_lo) pair_hi_q[ncwb_idx_q] <= 1'b1;
      for (int l = 0; l < LANES; l++)
        if (pair_hi_m1[l] && m1_comp[l]) pair_hi_q[op_m1[l].lq_idx] <= 1'b0;
    end
  end

  genvar gf;
  generate
    for (gf = 0; gf < LANES; gf++) begin : g_fwd
      logic        fwd_unused_idx;
      openpif_st_fwd u_fwd (
          .ld_valid_i       (e1_vld[gf] && op_e1[gf].is_load && !op_e1[gf].fault),
          .ld_pa_i          (op_e1[gf].pa),
          .ld_nbytes_i      (op_e1[gf].nbytes),
          .ld_seq_i         (op_e1[gf].seq),
          .ld_nc_i          (op_e1[gf].nc),
          .ld_no_fwd_i      (op_e1[gf].is_fp),
          .sq_valid_i       (sq_cam_v),
          .sq_pa_i          (sq_cam_pa),
          .sq_data_i        (sq_cam_data),
          .sq_nbytes_i      (sq_cam_nbytes),
          .sq_seq_i         (sq_cam_seq),
          .sq_nc_i          (sq_cam_nc),
          .sq_sc_i          (sq_cam_sc),
          .sq_pair_i        (sq_cam_pair),
          .sq_amo_pend_i    (sq_amo_pend),
          .fwd_hit_o        (fwd_hit_e1[gf]),
          .fwd_data_o       (fwd_data_e1[gf]),
          .fwd_idx_o        (fwd_idx_e1[gf]),
          .replay_o         (fwd_rpl_e1[gf]),
          .replay_wait_idx_o(fwd_wait_e1[gf])
      );
      assign fwd_unused_idx = 1'b0;
    end
  endgenerate

  // =====================================================================
  // M1：数据选择 / 完成 / replay / 异常
  // =====================================================================
  // ---- I-100b：M1 侧的拆分判定 + 槽分配（`x4k_*` 的唯一驱动点）-----------
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      x4k_split_m1[l] = 1'b0;
      x4k_hi_m1[l]    = 1'b0;
      x4k_sel_m1[l]   = '0;
      x4k_hit_m1[l]   = '0;
      x4k_save[l]     = 1'b0;
      x4k_free[l]     = 1'b0;
      x4k_save_nlo[l] = '0;
      x4k_save_data[l]= '0;
      if (mm_i && m1_vld[l] && !slot_dead_m1[l] && op_m1[l].is_load &&
          !op_m1[l].fault && !op_m1[l].nc && !op_m1[l].amo_rd && !op_m1[l].is_fp &&
          op_m1[l].cross4k) begin
        x4k_split_m1[l] = 1'b1;
        x4k_hit_m1[l]   = x4k_hit_vec(op_m1[l].lq_idx, op_m1[l].rob_tag,
                                      op_m1[l].seq);
        if (x4k_hit_m1[l] != '0) begin
          x4k_hi_m1[l]  = 1'b1;
          x4k_sel_m1[l] = x4k_first_hit(x4k_hit_m1[l]);
        end
      end
      // 请求位来自主 M1 comb（单驱动）
      x4k_save[l]      = m1_x4k_save_r[l];
      x4k_free[l]      = m1_x4k_free_r[l];
      x4k_save_nlo[l]  = m1_x4k_nlo_r[l];
      x4k_save_data[l] = m1_x4k_data_r[l];
    end
  end

  // 槽分配：优先空槽；满时按轮转指针覆盖（被覆盖项重新做低半读，无活锁）。
  // 同拍两 lane 都存槽时互斥；也不占用本拍被释放/已被另一 lane 选中的槽。
  always_comb begin
    automatic logic found;
    found = 1'b0;
    x4k_alloc_idx[0] = x4k_rr_q;
    for (int k = X4K_N - 1; k >= 0; k--) begin
      if (!found && !x4k_v_q[k] &&
          !(x4k_free[0] && (x4k_sel_m1[0] == 3'(k))) &&
          !(x4k_free[1] && (x4k_sel_m1[1] == 3'(k)))) begin
        x4k_alloc_idx[0] = 3'(k);
        found = 1'b1;
      end
    end
    found = 1'b0;
    x4k_alloc_idx[1] = x4k_rr_q + 3'd1;
    for (int k = X4K_N - 1; k >= 0; k--) begin
      if (!found && !x4k_v_q[k] &&
          !(x4k_save[0] && (x4k_alloc_idx[0] == 3'(k))) &&
          !(x4k_free[0] && (x4k_sel_m1[0] == 3'(k))) &&
          !(x4k_free[1] && (x4k_sel_m1[1] == 3'(k)))) begin
        x4k_alloc_idx[1] = 3'(k);
        found = 1'b1;
      end
    end
  end

  // 槽状态：flush 清年轻项 / 高半完成释放 / 低半存槽（轮转覆盖）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      x4k_v_q   <= '0;
      x4k_idx_q <= '0;
      x4k_tag_q <= '0;
      x4k_seq_q <= '0;
      x4k_nlo_q <= '0;
      x4k_lo_q  <= '0;
      x4k_rr_q  <= '0;
    end else begin
      for (int k = 0; k < X4K_N; k++) begin
        if (flush_valid_i && x4k_v_q[k] &&
            lsu_tag_younger(x4k_tag_q[k], flush_tag_i))
          x4k_v_q[k] <= 1'b0;
      end
      for (int l = 0; l < LANES; l++) begin
        if (x4k_free[l] && x4k_split_m1[l])
          x4k_v_q[x4k_sel_m1[l]] <= 1'b0;
      end
      for (int l = 0; l < LANES; l++) begin
        if (x4k_save[l] && x4k_split_m1[l] && !x4k_hi_m1[l]) begin
          x4k_v_q[x4k_alloc_idx[l]]   <= 1'b1;
          x4k_idx_q[x4k_alloc_idx[l]] <= op_m1[l].lq_idx;
          x4k_tag_q[x4k_alloc_idx[l]] <= op_m1[l].rob_tag;
          x4k_seq_q[x4k_alloc_idx[l]] <= op_m1[l].seq;
          x4k_nlo_q[x4k_alloc_idx[l]] <= x4k_save_nlo[l];
          x4k_lo_q[x4k_alloc_idx[l]]  <= x4k_save_data[l];
        end
      end
      if ((x4k_save[0] && x4k_split_m1[0] && !x4k_hi_m1[0]) |
          (x4k_save[1] && x4k_split_m1[1] && !x4k_hi_m1[1]))
        x4k_rr_q <= x4k_rr_q + 3'd1;
    end
  end

  always_comb begin
    sq_upd_v     = 1'b0;
    sq_upd_idx   = '0;
    sq_upd_data  = '0;
    sq_upd_skip  = 1'b0;
    sq_upd_wdone = 1'b0;
    m1_amo_disp  = 1'b0;
    m1_sc_disp   = 1'b0;
    m1_sc_probe_disp = 1'b0;
    for (int l = 0; l < LANES; l++) begin
      m1_wb[l]        = 1'b0;
      m1_data[l]      = '0;
      m1_comp[l]      = 1'b0;
      m1_rset[l]      = 1'b0;
      m1_rset_mshr[l] = 1'b0;
      m1_rset_id[l]   = 4'd0;
      m1_rset_sq[l]   = '0;
      m1_nc_load[l]   = 1'b0;
      m1_nc_want[l]   = 1'b0;
      m1_nc_rpl_nt[l] = 1'b0;
      m1_amo_old[l]   = '0;
      amo_done_v[l]   = 1'b0;
      m1_exc_cause[l] = 5'(EXC_NONE);
      m1_bus_err[l]   = 1'b0;
      m1_x4k_save_r[l] = 1'b0;
      m1_x4k_free_r[l] = 1'b0;
      m1_x4k_nlo_r[l]  = '0;
      m1_x4k_data_r[l] = '0;
      pair_set_m1[l]   = 1'b0;
      pair_hi_m1[l]    = 1'b0;
      pair_lo_m1[l]    = 1'b0;
    end
    // I-110：本拍 M1 的成对 load 属于哪一遍（低半 / 高半）。判据只看 LQ 项的
    //   `pair_hi_q`（低半读到数据时置位）与 op 自身的 `is_pair`。
    for (int l = 0; l < LANES; l++) begin
      pair_hi_m1[l] = m1_vld[l] && op_m1[l].is_load && op_m1[l].is_pair &&
                      !op_m1[l].fault && pair_hi_q[op_m1[l].lq_idx];
      pair_lo_m1[l] = m1_vld[l] && op_m1[l].is_load && op_m1[l].is_pair &&
                      !op_m1[l].fault && !pair_hi_q[op_m1[l].lq_idx];
    end

    for (int l = 0; l < LANES; l++) begin
      // LQ 槽已死的 load（被 flush 清掉 / 已释放）：不得完成、不得写 PRF、也不得
      // 报异常——它已经从架构上消失。其余 op（store/AMO/nc）slot_dead 恒 0。
      // I-172：护栏期内 load 不进完成/转发逻辑（改为重发等最老 store，见块末守卫）
      if (m1_vld[l] && !slot_dead_m1[l] &&
          !(i172_guard && op_m1[l].is_load && !op_m1[l].fault)) begin
        if (op_m1[l].fault) begin
          m1_exc_cause[l] = 5'(op_m1[l].exc_cause);
        end

        if (op_m1[l].is_load && !op_m1[l].fault && !op_m1[l].nc) begin
          if (op_m1[l].is_pair) begin
            // ---- I-110：成对 load（`th.ldd`）的两遍 ----------------------
            //   pass1（低半）：数据到手就写 `dst_preg`（= rd1 的 preg），并置
            //     `pair_hi_q` + 请求 LQ 重发；**不完成 LQ**（第二笔还没读）。
            //   pass2（高半）：I1 已把地址 +8、目的换成 preg2，这里按普通 load
            //     完成（写 PRF + 完成 LQ，ROB 收到第二个完成项）。
            //   任一遍出现异常：m1_comp 走 fault 分支（异常完成），另一笔作废。
            if (pair_hi_m1[l]) begin
              // 第二遍：与普通 load 完全相同（fwd / L1D 命中 / miss）
              if (fwd_rpl_m1[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b0;
                m1_rset_sq[l]   = fwd_wait_m1[l];
              end else if (fwd_hit_m1[l]) begin
                m1_wb[l]   = 1'b1;
                m1_data[l] = lsu_load_align({192'd0, fwd_data_m1[l]}, 4'd0,
                                            op_m1[l].nbytes, op_m1[l].uns);
              end else if (ld_rsp_v[l] && ld_rsp_hit[l]) begin
                m1_wb[l]   = 1'b1;
                m1_data[l] = lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                            ld_rsp_nbytes[l], op_m1[l].uns);
              end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b1;
                m1_rset_id[l]   = ld_rsp_miss_id[l];
              end
            end else begin
              // 第一遍（低半）
              if (fwd_rpl_m1[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b0;
                m1_rset_sq[l]   = fwd_wait_m1[l];
              end else if (fwd_hit_m1[l] || (ld_rsp_v[l] && ld_rsp_hit[l])) begin
                m1_wb[l]        = 1'b1;
                m1_data[l]      = fwd_hit_m1[l]
                                  ? lsu_load_align({192'd0, fwd_data_m1[l]}, 4'd0,
                                                   op_m1[l].nbytes, op_m1[l].uns)
                                  : lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                                   ld_rsp_nbytes[l], op_m1[l].uns);
                pair_set_m1[l]  = 1'b1;   // 置 pair_hi_q 并重发（读高半）
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b0;
              end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b1;
                m1_rset_id[l]   = ld_rsp_miss_id[l];
              end
            end
          end else if (x4k_split_m1[l]) begin
            // ---- I-100b：跨 4 KiB 页 load 的两拍 --------------------------
            automatic logic [3:0] nb_orig = 4'(lsu_size_bytes(op_m1[l].size));
            if (fwd_rpl_m1[l]) begin
              // 更老的重叠 store 还没写回：等它（槽保持不动）
              m1_rset[l]      = 1'b1;
              m1_rset_mshr[l] = 1'b0;
              m1_rset_sq[l]   = fwd_wait_m1[l];
            end else if (x4k_hi_m1[l]) begin
              // 高半：读回后与槽里的低半拼接
              if (fwd_hit_m1[l] || (ld_rsp_v[l] && ld_rsp_hit[l])) begin
                automatic logic [3:0] nlo = x4k_nlo_q[x4k_sel_m1[l]];
                automatic logic [63:0] lo_v = x4k_lo_q[x4k_sel_m1[l]];
                automatic logic [63:0] hi_v = fwd_hit_m1[l]
                                              ? fwd_data_m1[l]
                                              : lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                                               ld_rsp_nbytes[l], 1'b1);
                automatic logic [63:0] mg;
                mg = lo_v | (hi_v << (8 * 32'(nlo)));
                // 跨 4 KiB 的拆分 load 必须按**原始宽度**做符号扩展。
                // 旧写法 `64'($signed(x)) >>> n` 先强转成无符号 64 bit，
                // `>>>` 实际是逻辑移位 ⇒ lh/lw 跨页时零扩展（i100 的 lh
                // 定向用例实测 0x8877 而非 0xFFFF_FFFF_FFFF_8877）。
                if (!op_m1[l].uns && (nb_orig != 4'd8)) begin
                  case (nb_orig)
                    4'd1: mg = {{56{mg[7]}},  mg[7:0]};
                    4'd2: mg = {{48{mg[15]}}, mg[15:0]};
                    4'd4: mg = {{32{mg[31]}}, mg[31:0]};
                    default: ;
                  endcase
                end
                m1_wb[l]        = 1'b1;
                m1_data[l]      = mg;
                m1_x4k_free_r[l] = 1'b1;
              end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b1;
                m1_rset_id[l]   = ld_rsp_miss_id[l];
              end
            end else begin
              // 低半：拿到数据就存槽并重发（不写回、不完成）
              if (fwd_hit_m1[l] || (ld_rsp_v[l] && ld_rsp_hit[l])) begin
                m1_x4k_save_r[l] = 1'b1;
                m1_x4k_nlo_r[l]  = ld_rsp_nbytes[l];
                m1_x4k_data_r[l] = fwd_hit_m1[l]
                                   ? fwd_data_m1[l]
                                   : lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                                    ld_rsp_nbytes[l], 1'b1);
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b0;
              end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
                m1_rset[l]      = 1'b1;
                m1_rset_mshr[l] = 1'b1;
                m1_rset_id[l]   = ld_rsp_miss_id[l];
              end
            end
          end else if (fwd_rpl_m1[l]) begin
            // store 覆盖不足（或 FP load 遇到更老重叠 store）：等该 store wb_ack
            // 后重发（§7 R 行；FP 转发不在本 wave，memory.md §7 + fpu_vector.md §4）
            m1_rset[l]      = 1'b1;
            m1_rset_mshr[l] = 1'b0;
            m1_rset_sq[l]   = fwd_wait_m1[l];
          end else if (fwd_hit_m1[l]) begin
            // 只有整数 load 会走到这里：`openpif_st_fwd` 对 `is_fp` 恒不置 fwd_hit
            m1_wb[l]   = 1'b1;
            m1_data[l] = lsu_load_align({192'd0, fwd_data_m1[l]}, 4'd0,
                                        op_m1[l].nbytes, op_m1[l].uns);
          end else if (ld_rsp_v[l] && ld_rsp_hit[l]) begin
            m1_wb[l] = 1'b1;
            m1_data[l] = op_m1[l].is_fp
                         ? lsu_fp_load_align(ld_rsp_win[l], ld_rsp_off[l], ld_rsp_nbytes[l])
                         : lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                          ld_rsp_nbytes[l], op_m1[l].uns);
          end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
            // L1D miss（已分配或 mshr 满）：等 fill_done 后重发
            m1_rset[l]      = 1'b1;
            m1_rset_mshr[l] = 1'b1;
            m1_rset_id[l]   = ld_rsp_miss_id[l];
          end
        end

        // AMO 的读旧值拍：数据选择与 load 完全一致，但不置 LQ 完成、不回填 replay 之外的语义
        if (op_m1[l].amo_rd && !op_m1[l].nc) begin
          if (fwd_rpl_m1[l]) begin
            m1_rset[l]      = 1'b1;
            m1_rset_mshr[l] = 1'b0;
            m1_rset_sq[l]   = fwd_wait_m1[l];
          end else if (fwd_hit_m1[l]) begin
            m1_amo_old[l] = lsu_load_align({192'd0, fwd_data_m1[l]}, 4'd0,
                                           op_m1[l].nbytes, op_m1[l].uns);
            amo_done_v[l] = 1'b1;
          end else if (ld_rsp_v[l] && ld_rsp_hit[l]) begin
            m1_amo_old[l] = lsu_load_align(ld_rsp_win[l], ld_rsp_off[l],
                                           ld_rsp_nbytes[l], op_m1[l].uns);
            amo_done_v[l] = 1'b1;
          end else if (ld_rsp_v[l] && ld_rsp_miss[l]) begin
            m1_rset[l]      = 1'b1;
            m1_rset_mshr[l] = 1'b1;
            m1_rset_id[l]   = ld_rsp_miss_id[l];
          end
          if (amo_done_v[l]) begin
            m1_wb[l]   = 1'b1;
            m1_data[l] = m1_amo_old[l];
          end
        end

        // 非缓存 AMO（I-170）：旧值 + RMW 由 nc 原子序列在 L2/总线完成。
        //   队列项保持到响应回来；响应到达后由下一次注入的 M1 完成写回（旧值）与
        //   覆盖表（新值 + wdone），不再走 SQ drain 的重复写。
        if (l == 0 && op_m1[l].amo_rd && op_m1[l].nc) begin
          if (amo_nc_ok_q) begin
            amo_done_v[l] = 1'b1;
            if (nc_atom_err_q) begin
              // 总线错误：不写回旧值，按 store/AMO access fault 完成（cause 7）
              m1_bus_err[l] = 1'b1;
            end else begin
              m1_amo_old[l] = amo_nc_old_q;
              m1_wb[l]      = 1'b1;
              m1_data[l]    = amo_nc_old_q;
            end
          end else if (!amo_wait_nc_q && !fwd_rpl_m1[l] && !i172_guard) begin
            // I-93 的"更老同址 nc store 未落"判据同样适用于 AMO 读：fwd_rpl 时等
            m1_amo_disp = 1'b1;     // 见 lsu_nc.svh：组 nc 原子请求（独占读-算-写）
          end
        end

        // I-93：nc load 遇到更老的、同址重叠的 nc store ⇒ 等它 `wb_ack`（WN 已被
        //   L2 接受）后重发；本拍**不得**发起 nc 总线读（否则读到旧值）。
        //   I-141（已修）：这条 wait 曾与 fence 的"全部 load 完成"判据成环 ——
        //   `fence` 夹在 store 与 load 之间时，load 等 store 的 `wb_ack`，store 要等
        //   fence 退休才能 drain，而 fence 又在等这个 load（MMU/ISA_BARRIER 实测 LQ
        //   看门狗 8K 拍）。修法在屏障侧：`bar_done` / `l1d_clean_req` 改用
        //   `lq_bar_ok`（屏障感知判据，见 `bar_done_base` 与 openpif_lq 的
        //   `bar_exempt`），**不动**这条 wait 的语义（I-93 的 ERR_ORDER 保序不变）。
        if (op_m1[l].is_load && !op_m1[l].fault && op_m1[l].nc) begin
          if (fwd_rpl_m1[l]) begin
            m1_rset[l]      = 1'b1;
            m1_rset_mshr[l] = 1'b0;
            m1_rset_sq[l]   = fwd_wait_m1[l];
          end else if (!op_m1[l].amo_rd) begin
            // AMO 的读旧值拍不走普通 nc load 请求（由 m1_amo_disp 发原子请求），
            //   但仍要参与上面的 I-93 等待。
            // I-210：这里只登记**意图**；真正拿到 nc 通路（或保持寄存器）才算被
            //   吸收，见块末的 `m1_nc_load = want & nc_ld_absorb` 与重发兜底。
            m1_nc_want[l] = 1'b1;
          end
        end

        // LQ 完成：非 store 且（异常 || 已拿到写回数据且非 nc）
        // I-110：成对 load 的第一遍写完 preg1 后**不完成 LQ**（高半还没读），
        //   它靠 `m1_rset` 走重发；第二遍（pair_hi）按普通 load 完成。
        m1_comp[l] = !op_m1[l].is_store && !op_m1[l].amo_rd &&
                     (op_m1[l].fault || (m1_wb[l] && !op_m1[l].nc)) &&
                     !(pair_lo_m1[l] && m1_wb[l]);
      end
    end

    // I-172 护栏：上面把 load 的完成/转发整体屏蔽了，这里统一置"重发并等最老 store"。
    // 不完成、不写回、不发 nc 读；重发在 drain 完成（或该 store 被 flush）后自动恢复。
    if (i172_guard) begin
      for (int l = 0; l < LANES; l++) begin
        if (m1_vld[l] && !slot_dead_m1[l] && op_m1[l].is_load && !op_m1[l].fault) begin
          m1_wb[l]        = 1'b0;
          m1_data[l]      = '0;
          m1_comp[l]      = 1'b0;
          m1_nc_want[l]   = 1'b0;
          m1_rset[l]      = 1'b1;
          m1_rset_mshr[l] = 1'b0;
          m1_rset_sq[l]   = sq_dr_i;
          m1_x4k_save_r[l] = 1'b0;
          m1_x4k_free_r[l] = 1'b0;
          pair_set_m1[l]   = 1'b0;
        end
      end
    end

    // ---------------------------------------------------------------------
    // I-210：nc 请求**不得静默丢失**
    //   本拍没拿到 nc 通路、也没落进唯一的保持寄存器（`nc_ld_absorb=0`）的 nc
    //   load 必须改为 LQ 重发（nowait：没有外部等待目标）。旧实现只置
    //   `m1_nc_load` 就完事：一旦同拍有第二条 nc load（lane0 = LQ 重放注入 /
    //   AMO 读旧值，lane1 = 新发射，二者同拍被受理），窄路只认 lane0，lane1 的
    //   请求脉冲凭空消失 —— nc 引擎根本没收到这笔，nc_gate 却已释放，它的 LQ 项
    //   停在 `vld=1/cmp=0/rpp=0`，ROB 头永远等不到（par-perf 65.4M DEADLOCK）。
    //   重发是安全的：LQ 项仍有效，tag/PA/preg 全在 LQ payload 里，重发走与
    //   "等更老 nc store wb_ack"相同的既有路径。
    // ---------------------------------------------------------------------
    for (int l = 0; l < LANES; l++) begin
      m1_nc_load[l] = m1_nc_want[l] && nc_ld_absorb[l];
      if (m1_nc_want[l] && !nc_ld_absorb[l]) begin
        m1_rset[l]      = 1'b1;
        m1_rset_mshr[l] = 1'b0;
        m1_rset_sq[l]   = '0;
        m1_nc_rpl_nt[l] = 1'b1;
      end
    end

    // SC 的 rd 值（成败）：所有 SC 都经 AMO 队列注入 lane0。
    //   I-171：更老的 LR 还没完成时**不得判成败**（旧实现 SC 可能先于 LR 的 M1
    //   执行 ⇒ 保留位还没置起就查，必失败；实测 T20 8 次通过/16 次失败）。
    //   非缓存 SC 还要等 slave 独占写响应（跨 hart 监视器）。
    if (m1_vld[0] && op_m1[0].is_sc && !op_m1[0].fault) begin
      if (op_m1[0].nc) begin
        if (sc_nc_ok_q) begin
          amo_done_v[0]= 1'b1;       // 出队：SC 完成（否则 amo_busy 永久挡住新发射）
          if (nc_atom_err_q) begin
            m1_bus_err[0] = 1'b1;    // 总线错误 ⇒ cause 7（精确，不写 rd）
          end else begin
            m1_wb[0]     = 1'b1;
            m1_data[0]   = {63'd0, ~sc_nc_succ_q};
          end
        end else if (!sc_nc_go_q && !sc_probe_q && !lr_pend_q) begin
          if (!resv_hit_eff) begin
            // 本地保留未命中：本实现本来不访问内存直接判失败；但未映射/不可达的
            //   地址仍须报 access fault（参考模型在保留检查之前做可达性判定），
            //   因此先发一次纯读探测（不写、不带独占）。
            m1_sc_probe_disp = 1'b1;
          end else begin
            m1_sc_disp = 1'b1;       // 发独占写；成败由总线响应决定
          end
        end
      end else if (!lr_pend_q) begin
        m1_wb[0]     = 1'b1;
        m1_data[0]   = {63'd0, ~resv_hit_eff};
        amo_done_v[0]= 1'b1;
      end
    end

    // SQ 回填口：AMO 的 RMW 新值 / SC 的写/跳过标记
    if (amo_done_v[0] && op_m1[0].amo_rd && !m1_bus_err[0]) begin
      sq_upd_v   = 1'b1;
      sq_upd_idx = op_m1[0].sq_idx;
      if (op_m1[0].amo_rd && op_m1[0].nc) begin
        sq_upd_data  = amo_nc_new_q;
        sq_upd_skip  = 1'b0;
        sq_upd_wdone = 1'b1;    // 存储写已由 nc 原子序列完成，drain 只释放
      end else begin
        sq_upd_data  = amo_rmw_new_raw;
        sq_upd_skip  = 1'b0;
        sq_upd_wdone = 1'b0;
      end
    end else if (m1_vld[0] && op_m1[0].is_sc && !op_m1[0].fault && m1_wb[0]) begin
      // SC：命中则写、rd=0；否则不写、rd=1（memory.md §8）
      //   非缓存 SC：写由 nc 原子序列完成 ⇒ drain 一律不写；成功时才 wdone
      sq_upd_v    = 1'b1;
      sq_upd_idx  = op_m1[0].sq_idx;
      sq_upd_data = op_m1[0].sdata;
      if (op_m1[0].nc) begin
        sq_upd_skip  = 1'b1;
        sq_upd_wdone = sc_nc_ok_q && sc_nc_succ_q;
      end else begin
        sq_upd_skip  = !resv_hit_eff;
        sq_upd_wdone = 1'b0;
      end
    end
  end

  // ---- reservation 侧信号 -------------------------------------------------
  //   `sc_chk_v` 只在**真正消费保留位**的那一拍置起：
  //     * 更老的 LR 还在飞（`lr_pend_q`）⇒ 本次注入只是等待，不得清位；
  //     * 非缓存 SC 已发总线（`sc_nc_go_q`）或响应已到 ⇒ 保留位在首发那拍已清，
  //       后续注入不得再清（否则会误清更早/他处的保留位）。
  //   I-171：若等待期间也清位，LR 完成那拍的 `resv_set_v` 会被同一拍的 clear
  //   压掉（monitor 的复位分支优先），合法 LR/SC 序列永久伪失败。
  assign sc_chk_v[0]     = m1_vld[0] && op_m1[0].is_sc && !op_m1[0].fault && !fl_kill_m1[0] &&
                           !lr_pend_q &&
                           !(op_m1[0].nc && (sc_nc_go_q || sc_nc_ok_q));
  assign sc_chk_v[1]     = m1_vld[1] && op_m1[1].is_sc && !op_m1[1].fault && !fl_kill_m1[1] &&
                           !lr_pend_q;
  assign resv_chk_pa     = sc_chk_v[0] ? op_m1[0].pa : op_m1[1].pa;
  assign resv_chk_size   = sc_chk_v[0] ? op_m1[0].size : op_m1[1].size;
  assign resv_set_v      = (m1_vld[0] && op_m1[0].is_lr && m1_wb[0] && !op_m1[0].nc) ||
                           (m1_vld[1] && op_m1[1].is_lr && m1_wb[1] && !op_m1[1].nc);
  assign resv_set_pa     = (m1_vld[0] && op_m1[0].is_lr) ? op_m1[0].pa : op_m1[1].pa;
  assign resv_set_size   = (m1_vld[0] && op_m1[0].is_lr) ? op_m1[0].size : op_m1[1].size;
  assign resv_set_seq    = (m1_vld[0] && op_m1[0].is_lr) ? op_m1[0].seq  : op_m1[1].seq;

  // ---- 非缓存 LR：保留位在 NC 响应拍置起（I-171）------------------------
  //   nc load 不在 M1 完成（数据异步回来），旧实现只看 M1 的 `m1_wb` ⇒ nc LR 永远
  //   置不起保留位（实测 nc 页紧邻 LR/SC 也失败）。LR 的 pa/size/seq 随请求登记，
  //   响应带 `done_excl`（slave 监视器是否授予）。
  assign resv_set_v_nc     = nc_done_v && ncreq_is_lr_q && !nc_done_err &&
                             !nc_done_is_lr_kill();
  assign resv_set_pa_nc    = ncreq_pa_q;
  assign resv_set_size_nc  = ncreq_size_q;
  assign resv_set_seq_nc   = ncreq_seq_q;
  assign resv_set_global_nc= nc_done_excl;

  function automatic logic nc_done_is_lr_kill();
    // 错误路径上的 LR（已被 flush / 死代）不得建立保留位
    nc_done_is_lr_kill = (flush_valid_i && lsu_tag_younger(nc_done_tag, flush_tag_i)) ||
                         wb_dead_tag_i[nc_done_tag];
  endfunction

  // ---- 保留位：中间同粒度 store 的可见性（I-83b）--------------------------
  //   ISA：LR 与 SC 之间只要有**同 8 B 粒度**的 store（普通 store / AMO 都算），
  //   SC 就必须失败。这些 store 的"实际写"要等提交后 drain 才发生（`st_wr_v`），
  //   而 SC 的检查在 M1 —— 早于 drain。所以 SC 的命中还要看 SQ：存在
  //   「比 LR 年轻、比本 SC 老、同粒度」的有效项 ⇒ 命中作废。
  //   （SC 自己的 SQ 项 seq 相等，`lsu_is_older` 为 0，不会自废。）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      resv_lr_gran_q <= '0;
      resv_lr_seq_q <= '0;
    end else if (resv_set_v) begin
      resv_lr_gran_q <= resv_set_pa[PA_W-1:3];
      resv_lr_seq_q <= resv_set_seq;
    end
  end

  assign resv_hit_eff = resv_hit && !sc_iv_st;


  // ---- reservation 的清除条件 ------------------------------------------
  //   ISA（memory.md §8）：SC（成败）、trap/xret、sfence.vma、写 satp、以及比 LR
  //   更年轻的同 8 B 粒度 store。**分支误预测不得清除**：它不是架构事件，LR/SC
  //   之间被一次 redirect 打断就让 SC 失败属于"实现自选的伪失败"，会让合法序列
  //   （m2_amo_ext E5：`lr.d.rl` … `sc.w.rl`）在随机预测下翻车。
  //   区分手段（I-171 修正）：本拍 flush 的类型由 `flush_kind_i` 直接给出
  //   （`openpif_flush_ctrl` 的 flush_kind：01=分支误预测的部分截断，10=W1 架构
  //   事件的全截断）。只有**架构事件**（trap/中断/xret/CSR/sfence/fence.i）才清
  //   保留位；分支误预测不清。旧实现用"flush_tag 距 ROB 头 < 6"猜架构事件，在
  //   紧循环里分支标签恰好落在窗口内 ⇒ 每次环退出都误清保留位（实测 8 次环通过、
  //   16 次必失败）。
  //   另外若 LR 自身比 flush 点年轻（被冲刷），保留位必须作废，避免错误路径的 LR
  //   泄漏到架构路径。
  logic [SEQ_W-1:0] flush_seq;
  logic             flush_arch, flush_kill_lr;
  assign flush_seq     = lsu_po_seq(po_base, rob_head_ext_i[ROB_W-1:0], flush_tag_i);
  assign flush_arch    = flush_valid_i && (flush_kind_i == 2'b10);
  assign flush_kill_lr = flush_valid_i && resv_valid &&
                         lsu_is_older(flush_seq, resv_lr_seq_q);   // flush 点比 LR 老 ⇒ LR 被冲刷

  assign resv_clear      = flush_arch | flush_kill_lr | (|sc_chk_v);

  // ---- LR 在飞追踪（I-171）：SC 必须等更老的 LR 完成再判成败 -------------
  //   旧实现允许 SC 先于（miss 重放的）LR 的 M1 执行：那时保留位还没置起，SC 必
  //   失败 —— 与实现无关的伪失败。队列化 SC 后，这里只负责"更老 LR 是否完成"。
  logic lr_commit;     // 本拍**被追踪的那条** LR 完成
  assign lr_commit = (resv_set_v &&
                      ((m1_vld[0] && op_m1[0].is_lr && op_m1[0].rob_tag == lr_tag_q) ||
                       (m1_vld[1] && op_m1[1].is_lr && op_m1[1].rob_tag == lr_tag_q))) ||
                     (resv_set_v_nc && (nc_done_tag == lr_tag_q));

  // 完成项异常（M1 故障 / 总线 access fault）的最终汇总在 `openpif_lsu_wb.svh`：
  //   那里同时能看到 ncwb / ncs 保持项，三者共用一个 lane 的 cause/tval 选择。


