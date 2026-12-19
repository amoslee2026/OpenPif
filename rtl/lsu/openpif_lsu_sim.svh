// =============================================================================
// openpif_lsu_sim.svh — 仿真 trace 与断言
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：`ifndef SYNTHESIS` 的流水 trace（+lsu_trace=FILE）与仿真断言
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §7
// @agent-caution 仅仿真；`always_ff @(posedge clk_i)` 无复位，切勿在综合路径引用
// =============================================================================
  // =====================================================================
  // 仿真侧数据通路 trace（+lsu_trace=FILE，仅 SYNTHESIS 外）
  //   S : store 到达 M1（进入 SQ 的 pc/地址/数据）
  //   L : load 在 M1 拿到写回数据（数据来源 fwd/L1D，附命中转发标志）
  //   X : load 在 M1 未拿到数据（replay：等 store ack / L1D fill）
  //   W : SQ drain 真正写 L1D（pa/字节使能/数据/SQ 项）
  // 用于把 RTL 的读值回溯到"哪条 store 写了该地址、写的是什么"。
  // =====================================================================
`ifndef SYNTHESIS
  initial begin
    lsu_trc_fd = 0;
    if ($value$plusargs("lsu_trace=%s", lsu_trc_path))
      lsu_trc_fd = $fopen(lsu_trc_path, "w");
  end
  final begin
    if (lsu_trc_fd != 0) $fclose(lsu_trc_fd);
  end

  always_ff @(posedge clk_i) begin
    if (lsu_trc_fd != 0) begin
      for (int l = 0; l < LANES; l++) begin
        if (m1_vld[l] && op_m1[l].is_store && !op_m1[l].fault &&
            (op_m1[l].amo_op == AMO_NONE) && !op_m1[l].is_sc) begin
          $fwrite(lsu_trc_fd,
                  "S pc=%016x va=%016x pa=%016x n=%0d data=%016x sq=%0d tag=%0d seq=%0d t=%0t\n",
                  op_m1[l].pc, op_m1[l].va, op_m1[l].pa, op_m1[l].nbytes,
                  op_m1[l].sdata, op_m1[l].sq_idx, op_m1[l].rob_tag, op_m1[l].seq, $time);
        end
        if (m1_vld[l] && op_m1[l].is_load && !op_m1[l].fault && !op_m1[l].nc) begin
          if (m1_wb[l]) begin
            $fwrite(lsu_trc_fd,
                    "L pc=%016x va=%016x pa=%016x n=%0d data=%016x fwd=%0d tag=%0d seq=%0d t=%0t\n",
                    op_m1[l].pc, op_m1[l].va, op_m1[l].pa, op_m1[l].nbytes,
                    m1_data[l], fwd_hit_m1[l], op_m1[l].rob_tag, op_m1[l].seq, $time);
          end else if (m1_rset[l]) begin
            $fwrite(lsu_trc_fd,
                    "X pc=%016x va=%016x pa=%016x n=%0d wait_mshr=%0d wait_sq=%0d tag=%0d t=%0t\n",
                    op_m1[l].pc, op_m1[l].va, op_m1[l].pa, op_m1[l].nbytes,
                    m1_rset_mshr[l], m1_rset_sq[l], op_m1[l].rob_tag, $time);
          end
        end
      end
      if (st_req_fire) begin
        $fwrite(lsu_trc_fd,
                "W pa=%016x be=%04x data=%032x sq=%0d part=%0b seq=%0d t=%0t\n",
                l1d_st_pa, l1d_st_be, l1d_st_data, sq_dr_i, dr_part, sq_dr_entry.seq, $time);
      end
      if (nc_req_v && nc_req_r && nc_req_store) begin
        $fwrite(lsu_trc_fd,
                "WN pa=%016x n=%0d data=%016x sq=%0d t=%0t\n",
                nc_req_pa, nc_req_nbytes, nc_req_wdata, nc_req_idx, $time);
      end
      // PTW 只读 probe（§5.1）：PH = 行内命中（含脏行）、PM = miss（转 L2）、
      // PN = 该 miss 的 NC 读被 probe 通道受理（独立 id=2）
      if (ptw_l1d_hit) begin
        $fwrite(lsu_trc_fd, "PH pa=%016x data=%016x err=%0b t=%0t\n",
                ptw_pa_q, ptw_l1d_data, ptw_l1d_err, $time);
      end
      if (ptw_l1d_miss) begin
        $fwrite(lsu_trc_fd, "PM pa=%016x t=%0t\n", ptw_pa_q, $time);
      end
      if (ptw_nc_v && ptw_nc_r) begin
        $fwrite(lsu_trc_fd, "PN pa=%016x id=2 t=%0t\n", ptw_pa_q, $time);
      end
    end
  end

  // ---------------------------------------------------------------------
  // 屏障（fence/SYNC/CMO）等待状态：逐项展开 `bar_done` 的判据。
  //   正常屏障只等几拍，逐拍打印会淹没 trace；这里对每个屏障事件打印前 8 拍，
  //   之后每 128 拍打一行 —— 既能看清正常路径，又能把"永久挂住"的那一项钉出来。
  //   字段：kind / sq 计数 / dr_v(已退休待写回) / st_if_q(写口在途) / lq 计数 /
  //        lq_all_done / e1m1 / nc_busy / ncwb / ncld / l1d_mshr_full
  //   另在 drain 选中项时给 `dr=`（rob_tag/seq/committed），用于确认"卡在更年轻的
  //   未退休 store"还是"卡在已退休未写回"。
  // ---------------------------------------------------------------------
  integer bar_trc_cnt;
  integer nc_trc_cnt;
  integer ld_trc_cnt;
  always_ff @(posedge clk_i) begin
    if (lsu_trc_fd != 0) begin
      if (bar_done) begin
        $fwrite(lsu_trc_fd, "BD kind=%0b%0b%0b dirty=%0b t=%0t\n",
                bar_fence_q, bar_sync_q, bar_cmo_q, l1d_dirty_any, $time);
      end
      if (l1d_clean_done) begin
        $fwrite(lsu_trc_fd, "BC clean-all done dirty=%0b t=%0t\n",
                l1d_dirty_any, $time);
      end
      if (bar_pending_q) begin
        if (bar_trc_cnt < 8 || (bar_trc_cnt % 128) == 0) begin
          $fwrite(lsu_trc_fd,
                  "B kind=%0b%0b%0b sq_cnt=%0d dr_v=%0b st_if=%0b lq_cnt=%0d lq_done=%0b pipe=%0b%0b nc=%0b ncwb=%0b ncld=%0b mshr=%0b t=%0t\n",
                  bar_fence_q, bar_sync_q, bar_cmo_q, sq_count, sq_dr_v, st_if_q,
                  lq_count, lq_all_done, e1_vld[0], m1_vld[0],
                  nc_busy, ncwb_vld_q, ncld_pend_q, l1d_mshr_full, $time);
          if (sq_dr_v) begin
            $fwrite(lsu_trc_fd, "  dr sq=%0d tag=%0d seq=%0d cmt=%0b ack=%0b t=%0t\n",
                    sq_dr_i, sq_dr_entry.rob_tag, sq_dr_entry.seq,
                    sq_dr_entry.committed, sq_dr_entry.wb_ack, $time);
          end
        end
        bar_trc_cnt <= bar_trc_cnt + 1;
      end else begin
        bar_trc_cnt <= 0;
      end

      // L1D 写回/clean/fill/MSHR 状态（+lsu_trace）：L2 口握手与静止点的取证。
      //   每 64 拍打一行（状态忙时才计数），足够看清"请求发出但 ready 恒 0"这类挂死。
      if (u_l1d.wb_state_q != 2'd0 || u_l1d.cln_state_q != 3'd0 || u_l1d.ms_any ||
          u_l1d.fill_busy_q || l2_wr_valid_o || l1d_l2_req_v) begin
        if ((ld_trc_cnt % 64) == 0) begin
          $fwrite(lsu_trc_fd,
                  "LD wb=%0d cln=%0d cnt=%0d ms=%0b/%0b fill=%0b/%0d reqv=%0b/%016x reqrdy=%0b wrv=%0b/0x%x wrrdy=%0b mshrf=%0b dirty=%0b t=%0t\n",
                  u_l1d.wb_state_q, u_l1d.cln_state_q, u_l1d.cln_cnt_q,
                  u_l1d.ms_any, u_l1d.ms_sent_q[0], u_l1d.fill_busy_q, u_l1d.fill_cnt_q,
                  l1d_l2_req_v, u_l1d.l2_req_pa_o, l2_req_ready_i,
                  l2_wr_valid_o, l2_wr_pa_o, l2_wr_ready_i,
                  l1d_mshr_full, l1d_dirty_any, $time);
        end
        ld_trc_cnt <= ld_trc_cnt + 1;
      end else begin
        ld_trc_cnt <= 0;
      end

      // NC 通道静止状态（+lsu_trace）：`nc_gate` 高时新的 nc 访存发不出去，
      //   若某个项一直不消就会把发起方（IQ 里的 nc load/store）永久挡在发射口。
      //   逐项展开 `nc_gate` 的组成，并给出保持项的 idx/tag 与写回槽占用。
      //   每个"gate 持续有效"事件打印前 8 拍，之后每 256 拍一行。
      if (nc_gate) begin
        if (nc_trc_cnt < 8 || (nc_trc_cnt % 256) == 0) begin
          $fwrite(lsu_trc_fd,
                  "NG pipe=%0b busy=%0b wb=%0b wbk=%0b pend=%0b drnc=%0b m1c=%0b%0b m1w=%0b%0b wbi=%0d wbt=%0d t=%0t\n",
                  nc_any_pipe, nc_busy, ncwb_vld_q, ncwb_kill_q, ncld_pend_q,
                  (sq_dr_v && !sq_dr_entry.fault && sq_dr_entry.nc),
                  m1_comp[0], m1_comp[1], m1_wb[0], m1_wb[1],
                  ncwb_idx_q, ncwb_tag_q, $time);
          $fwrite(lsu_trc_fd,
                  "  st e1=%0b%0b/%0b%0b m1=%0b%0b/%0b%0b i1=%0b%0b rpl=%0b amo_q=%0b amo_go=%0b t=%0t\n",
                  e1_vld[0], e1_vld[1], op_e1[0].nc, op_e1[1].nc,
                  m1_vld[0], m1_vld[1], op_m1[0].nc, op_m1[1].nc,
                  i1_vld[0], i1_vld[1], rpl_go, amo_q_v, amo_go, $time);
          $fwrite(lsu_trc_fd,
                  "  pc e1=%016x/%016x m1=%016x/%016x t=%0t\n",
                  op_e1[0].pc, op_e1[1].pc,
                  op_m1[0].pc, op_m1[1].pc, $time);
        end
        nc_trc_cnt <= nc_trc_cnt + 1;
      end else begin
        nc_trc_cnt <= 0;
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // 屏障排空不变量（SIM）
  //   I-12a（安全性）：`bar_done` 放行的那一拍，SQ 里不得还有"已退休未写回"的 store，
  //     写口也不得有在途请求——否则屏障会在更老的 store 之前被放行，内存序被破坏。
  //   I-12b（活性）：屏障不得无限挂住。判据是"只要还有更老的已退休 store / 读口未完成
  //     / LSU 流水未排空/ nc 在途，就继续等；否则必须 ack"。用 64K 拍的超时看门狗表达
  //     —— 它抓的是"把 `sq_bar_ok` 换回 `sq_empty`（SQ 全空）"这类回归：屏障自己是
  //     ROB 头时 SQ 里可能永远留着更年轻的未退休 store，条件永不成立（实测
  //     m1_store_mix：sq_cnt=1 dr_v=0 其余全满足，retired 冻结 1227）。
  //     超时行会把**当前阻塞项**一起打出来，便于定位。
  integer bar_stuck_cnt;
  integer st_if_stuck_cnt;
  integer sq_dr_stuck_cnt;
  bit     lsu_stuck_en;
  initial lsu_stuck_en = $test$plusargs("lsu_stuck");
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      bar_stuck_cnt <= 0;
    end else if (!bar_pending_q) begin
      bar_stuck_cnt <= 0;
    end else begin
      bar_stuck_cnt <= bar_stuck_cnt + 1;
      if (bar_stuck_cnt > 65536) begin
        $display("DBG bar: ms_any=%b maint=%b fill=%b wb_st=%0d cln=%0d dvm=%b",
                 u_l1d.ms_any, u_l1d.mshr_maint, u_l1d.fill_busy_q,
                 u_l1d.wb_state_q, u_l1d.cln_state_q, u_l1d.dvm_active);
        $error("lsu: barrier stuck >64K cycles (fence=%0b sync=%0b cmo=%0b): sq_cnt=%0d dr_v=%0b st_if=%0b sq_empty=%0b lq_done=%0b pipe=%0b nc=%0b ncwb=%0b ncld=%0b mshr=%0b clean_done=%0b",
               bar_fence_q, bar_sync_q, bar_cmo_q,
               sq_count, sq_dr_v, st_if_q, sq_empty, lq_all_done, pipe_busy,
               nc_busy, ncwb_vld_q, ncld_pend_q, l1d_mshr_full, l1d_clean_done);
        bar_stuck_cnt <= 0;   // 只报一次，避免刷屏
      end
    end
    if (rst_n_i && bar_done && (sq_dr_v || st_if_q))
      $error("lsu: barrier acked with a committed store still pending (tag=%0d dr_v=%0b st_if=%0b)",
             sq_dr_entry.rob_tag, sq_dr_v, st_if_q);

    // I-13（fence.i clean-all，SIM）：fence 通道 ack 的那一拍，L1D **不得**还有脏行，
    //   也不得有写回/填充在途 —— 否则 L1I 失效后的回填会从 L2 取到旧行
    //   （self-modifying code 取回旧指令）。把 `l1d_clean_done` 从 `bar_done`
    //   里去掉时，这条断言与 tb_l1d T12 / tb_lsu_top T40 会一起变红。
    if (rst_n_i && fence_done_o && (l1d_dirty_any || l1d_clean_req && !l1d_clean_done))
      $error("lsu: fence.i acked while the L1D still has dirty/writeback data (dirty=%0b clean_done=%0b)",
             l1d_dirty_any, l1d_clean_done);

    // I-12c（活性，SIM）：L1D 写口在途项不得无限挂住。ACT Zicsr / cluster T25 的
    //   静默停摆表现为 `sq_bar_ok=!sq_dr_v&&!st_if_q` 恒 0；这里把"st_if_q 连续
    //   256 拍无 done/miss"变成首现场报错，并打印阻塞项。
    if (!rst_n_i) st_if_stuck_cnt <= 0;
    else if (!st_if_q || !lsu_stuck_en || l1d_mshr_full || bar_pending_q)
      st_if_stuck_cnt <= 0;
    else begin
      st_if_stuck_cnt <= st_if_stuck_cnt + 1;
      if (st_if_stuck_cnt == 4096)
        $error("lsu: store in-flight stuck >256 cycles: idx=%0d part=%0b dr_v=%0b dr_l1d=%0b st_v=%0b st_r=%0b done=%0b miss=%0b mshr_full=%0b ms_any=%0b",
               st_if_idx_q, st_if_part_q, sq_dr_v, dr_l1d, l1d_st_v, l1d_st_r,
               l1d_st_done, l1d_st_miss, l1d_mshr_full, u_l1d.ms_any);
    end
    // I-12d（活性，SIM）：已退休 store（`sq_dr_v`）连续 256 拍拿不到 ack。
    //   CSR/fence 串行项等 `sq_bar_ok=!sq_dr_v&&!st_if_q`；同一看门狗覆盖
    //   cluster T25 / ACT Zicsr 的静默停摆。
    if (!rst_n_i) sq_dr_stuck_cnt <= 0;
    else if (!(sq_dr_v && !sq_dr_ack) || !lsu_stuck_en || l1d_mshr_full || bar_pending_q)
      sq_dr_stuck_cnt <= 0;
    else begin
      sq_dr_stuck_cnt <= sq_dr_stuck_cnt + 1;
      if (sq_dr_stuck_cnt == 4096)
        $error("lsu: committed store no-ack >256 cycles: idx=%0d tag=%0d dr_l1d=%0b st_v=%0b st_r=%0b st_if=%0b done=%0b miss=%0b mshr_full=%0b ms_any=%0b vec_blk=%0b bar=%0b",
               sq_dr_i, sq_dr_entry.rob_tag, dr_l1d, l1d_st_v, l1d_st_r, st_if_q,
               l1d_st_done, l1d_st_miss, l1d_mshr_full, u_l1d.ms_any, vec_blk,
               bar_pending_q);
    end
  end
`endif

`ifndef SYNTHESIS
  // 结构性不变量（SIM）：**异常 AMO 不得出现在 `amo_q`**（m2_amo L9 停摆的根因）。
  //   非对齐/跨 4 KB 的 AMO 在 AGU 当拍判 fault，架构效果只有陷阱；一旦入队，它的
  //   读旧值会带着 `wait_sq` 永久重放，`amo_busy` 从此刻挡住所有新访存发射。
  //   这条断言把"有人又把 `amo_push` 的 fault 过滤去掉"钉成首拍报错。
  always_comb begin
    if (amo_q_v && amo_q_op.fault)
      $error("lsu: faulting AMO queued in amo_q (pc=%016x tag=%0d) — must only trap, never RMW",
             amo_q_op.pc, amo_q_op.rob_tag);
  end
`endif

`ifndef SYNTHESIS
  // 看门狗（SIM，+lsu_wd 打开）：LSU 发射口长期不就绪 ⇒ 打印全部阻塞组成
  //   （区分 LSU 自身门控与上游 IQ 不发送）。正常回归/综合不带该 plusarg，绝不打印。
  bit lsu_wd_en;
  initial lsu_wd_en = $test$plusargs("lsu_wd");
  integer iss_stuck_cnt;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i || (issue_ready_o[0] && issue_ready_o[1])) begin
      iss_stuck_cnt <= 0;
    end else if (lsu_wd_en) begin
      iss_stuck_cnt <= iss_stuck_cnt + 1;
      if (iss_stuck_cnt == 4096) begin
        $display("[lsu-issue-stuck] ready=%0b%0b valid=%0b%0b room=%0b%0b e1free=%0b%0b bar=%0b blk=%0b ncgate=%0b amobusy=%0b(amo_q=%0b pipe=%0b order=%0b) lq=%0d sq=%0d rpl=%0b rpl_idx=%0d t=%0t",
                 issue_ready_o[0], issue_ready_o[1], issue_valid_i[0], issue_valid_i[1],
                 room[0], room[1], e1_free[0], e1_free[1], bar_pending_q, lq_blk,
                 nc_gate, amo_busy, amo_q_v, amo_any_pipe, amo_order_q,
                 lq_count, sq_count, lq_rpl_v, lq_rpl_i, $time);
        iss_stuck_cnt <= 0;
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // 看门狗（SIM，+lsu_wd 打开）：`amo_q` 项长期不消失 ⇒ 该 AMO 的读旧值永远完成
  //   不了，而 `amo_busy` 会挡住**所有**新访存发射（ROB 头的 load 永远发不出去）。
  //   打印项身份与所有阻塞组成，便于区分"等 store 写回 / 等 fill / 等 aq 应答"
  //   还是"该项已被 flush 却还挂着"（m2_amo 的 retired=955 停摆就是这样定位的）。
  integer amo_stuck_cnt;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i || !amo_q_v) begin
      amo_stuck_cnt <= 0;
    end else if (lsu_wd_en) begin
      amo_stuck_cnt <= amo_stuck_cnt + 1;
      if (amo_stuck_cnt == 8192) begin
        $display("[lsu-amo-stuck] pc=%016x tag=%0d sq=%0d seq=%0d wait_sq=%0b/%0d wait_fill=%0b rl=%0b rl_wait=%0b(order_st=%0b lq_done=%0b) aq_order=%0b pipe=%0b m1=%0b t=%0t",
                 amo_q_op.pc, amo_q_op.rob_tag, amo_q_op.sq_idx, amo_q_op.seq,
                 amo_wait_sq_q, amo_wait_sq_i_q, amo_wait_fill_q,
                 amo_q_op.amo_rl, amo_rl_wait, amo_older_st_pend, lq_all_done,
                 amo_order_q, amo_any_pipe, m1_vld[0], $time);
        amo_stuck_cnt <= 0;
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // 定向不变量（NC store ack）：完成只允许 ack "索引 + rob_tag 都匹配" 的 drain 项。
  //   `dr_nc_ack` 必须带 `nc_done_tag == sq_dr_entry.rob_tag`：只比索引时，被 flush
  //   的旧 NC store 完成若撞上复用同索引的新 drain 项，会把新 store 误判成已写
  //   （丢一次写）。这里把"索引命中但 tag 不匹配 ⇒ 不得 ack"钉死；若将来有人把
  //   tag 比较删掉，这条断言会立刻抓到（正常 ack 两值恒等，不受影响）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && nc_done_v && nc_done_store && dr_nc &&
        (nc_done_idx == 7'(sq_dr_i)) && (nc_done_tag != sq_dr_entry.rob_tag)) begin
      assert (!dr_nc_ack)
        else $error("lsu: stale NC store completion (tag=%0d) acked drain (tag=%0d idx=%0d)",
                    nc_done_tag, sq_dr_entry.rob_tag, sq_dr_i);
    end
  end

  // 看门狗（SIM）：一条 load 在 M1 必须拿到数据（m1_wb）或登记 replay（m1_rset）。
  //   两者都没有 = 这次完成被静默丢弃 → 它的 LQ 项永远不完成 → 退休停摆，随后
  //   只有 flush 风暴能把机器搅乱（实测 abort 前的形状）。正常路径由 I-2 的固定
  //   对齐（E1 唯一可停级 + L1D 两拍响应）保证至少一支成立；一旦这里报错，说明
  //   响应/对齐已经错位，是"complete 打到已释放索引 / 退休停摆"的上游根因。
  always_ff @(posedge clk_i) begin
    for (int l = 0; l < LANES; l++) begin
      if (rst_n_i && m1_vld[l] && op_m1[l].is_load && !op_m1[l].fault &&
          !op_m1[l].nc && !op_m1[l].amo_rd &&
          !m1_wb[l] && !m1_rset[l] && !m1_comp[l])
        $error("lsu: lane %0d load pc=%016x dropped without wb/replay (lq=%0d tag=%0d)",
               l, op_m1[l].pc, op_m1[l].lq_idx, op_m1[l].rob_tag);
    end
  end

  // 完成侧兜底：任何 `lq_comp_v` 指向的槽必须当前有效。槽已死仍报完成就是
  // `lq: complete idx not allocated` 的直接前因（时序上是"flush 清槽、下一拍完成"）。
  always_ff @(posedge clk_i) begin
    for (int l = 0; l < LANES; l++) begin
      if (rst_n_i && lq_comp_v[l] && !lq_vld_vec[lq_comp_i[l]])
        $error("lsu: lane %0d completion for dead LQ slot %0d (tag=%0d)",
               l, lq_comp_i[l], m1_comp[l] ? op_m1[l].rob_tag : ncwb_tag_q);
      // 写回/ROB 完成也不得为死槽 load 发出（它的 ROB 项已被 flush 清掉）。
      if (rst_n_i && wb_valid_o[l] && slot_dead_m1[l])
        $error("lsu: lane %0d WB/completion for dead-slot load (lq=%0d tag=%0d)",
               l, op_m1[l].lq_idx, op_m1[l].rob_tag);
    end
  end

  // =====================================================================
  // I-210 永久护栏：nc 请求/完成**不得静默丢失**
  //   A6  M1 的 nc load 必须有去向：被 nc 通路吸收（`nc_ld_absorb`）或改判 LQ
  //       重发（`m1_rset`）。两者皆无 ⇒ 请求脉冲消失、nc 引擎根本没收到这笔，
  //       nc_gate 随即释放，而 LQ 项停在 `vld=1/cmp=0/rpp=0` 永不完成
  //       （par-perf 65.4M DEADLOCK 的现场）。旧看门狗显式排除 `!nc`，所以从未
  //       报过。变异：删掉 m1.svh 的"want & absorb / 重发兜底"块 ⇒ 本拍打停。
  //   A6b `m1_nc_load` 只能是"意图 ∧ 被吸收"，否则请求脉冲会发给一笔 nc_path
  //       没登记的 op（完成回来时 idx/tag 对不上，只有 A2 会报）。
  //   A7  ncwb 播出必须真的落到它选中的那个写回槽（同槽 valid、同 tag）。否则
  //       完成被"消费"却没播出。变异：把 `comp0_free` 里的
  //       `!m1_st[0]/!upd_use[0]/!slot_dead_m1[0]` 删掉，同拍有 store 完成/
  //       基址回写/死槽时本断言立刻打停。
  // =====================================================================
  // I-641：捕获落地检查的上一拍影子
  logic             nc_cap_d_q;
  logic [ROB_W-1:0] nc_cap_tag_q;   // 注意：`nc_cap_tag_q` 与断言里的同名
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      nc_cap_d_q   <= 1'b0;
      nc_cap_tag_q <= '0;
    end else begin
      nc_cap_d_q <= nc_ld_cap;
      if (nc_ld_cap)
        nc_cap_tag_q <= m1_nc_want[0] ? op_m1[0].rob_tag : op_m1[1].rob_tag;
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < LANES; l++) begin
        if (m1_vld[l] && op_m1[l].is_load && !op_m1[l].fault && op_m1[l].nc &&
            !op_m1[l].amo_rd && !slot_dead_m1[l] &&
            m1_nc_want[l] && !nc_ld_absorb[l] && !m1_rset[l])
          $error("lsu: nc load left M1 with no request / no hold capture / no replay (I-210): lane=%0d pc=%016x lq=%0d tag=%0d pend=%0b rdy=%0b want=%0b%0b absorb=%0b%0b t=%0t",
                 l, op_m1[l].pc, op_m1[l].lq_idx, op_m1[l].rob_tag,
                 ncld_pend_q, nc_req_r, m1_nc_want[1], m1_nc_want[0],
                 nc_ld_absorb[1], nc_ld_absorb[0], $time);
        if (m1_nc_load[l] && !(m1_nc_want[l] && nc_ld_absorb[l]))
          $error("lsu: nc load request pulse without being absorbed (I-210): lane=%0d pc=%016x tag=%0d t=%0t",
                 l, op_m1[l].pc, op_m1[l].rob_tag, $time);
      end
      if (ncwb_use0 && (!wb_valid_o[0] || (wb_tag_o[0] != ncwb_tag_q)))
        $error("lsu: ncwb completion consumed writeback slot0 without being written back (I-210): tag=%0d idx=%0d slot_vld=%0b slot_tag=%0d t=%0t",
               ncwb_tag_q, ncwb_idx_q, wb_valid_o[0], wb_tag_o[0], $time);
      // A9（I-641）：**捕获必须落地**。`nc_ld_cap` 那一拍 `nc_ld_absorb` 已把这笔
      //   nc load 记成"被吸收"（`m1_nc_load=1`，既不重发也不再发请求），所以下一拍
      //   保持寄存器必须装着同一条 op 的 tag。旧实现在同一拍若"残留 `ncld_tag_q`
      //   年轻于 flush 点"，整个捕获分支被跳过 ⇒ 请求既不发也不存，
      //   `rpp=0/cmp=0/nc_gate=0`，LQ 项永挂（67.64M 现场）。
      //   下一拍 flush 掉它是合法路径（LQ 项同拍被清），不算丢失。
      //   变异：把 pipe.svh 该行前面的 `ncld_pend_q &&` 删掉 ⇒ 本断言打停。
      // A10（I-641 对称面）：`nc_ld_slot` 把某 lane 记成"直发"的那一拍，请求必须
      //   真的上口且带该 lane 的 tag —— 否则同样是"吸收已记账、请求没发"的丢失。
      //   （`ncld_pend_q=1` 时 slot=0，保持项走它自己的分支，不冲突。）
      if (nc_ld_slot && |m1_nc_want) begin
        automatic logic [ROB_W-1:0] exp_tag = m1_nc_want[0] ? op_m1[0].rob_tag
                                                             : op_m1[1].rob_tag;
        if (!nc_req_v || (nc_req_tag != exp_tag))
          $error("lsu: nc load credited as directly issued but no matching request (I-641): want=%0b%0b req_v=%0b req_tag=%0d exp=%0d t=%0t",
                 m1_nc_want[1], m1_nc_want[0], nc_req_v, nc_req_tag, exp_tag, $time);
      end
      if (nc_cap_d_q && !(ncld_pend_q && (ncld_tag_q == nc_cap_tag_q)) && !flush_valid_i)
        $error("lsu: nc load capture vanished without being issued or kept (I-641): tag=%0d pend=%0b ncld_tag=%0d t=%0t",
               nc_cap_tag_q, ncld_pend_q, ncld_tag_q, $time);
      if (ncwb_use1 && (!wb_valid_o[1] || (wb_tag_o[1] != ncwb_tag_q)))
        $error("lsu: ncwb completion consumed writeback slot1 without being written back (I-210): tag=%0d idx=%0d slot_vld=%0b slot_tag=%0d t=%0t",
               ncwb_tag_q, ncwb_idx_q, wb_valid_o[1], wb_tag_o[1], $time);
      // A8 ncwb 不得被"新完成"覆盖掉尚未消费的旧项。nc 通路一次只承载一笔，
      //   `nc_gate` 也含 `ncwb_vld_q`，但 **LQ 重放绕过 nc_gate**（rpl_go 只看
      //   e1_free/tlb/grant），所以理论上存在"旧项等槽 + 新 nc 事务完成覆盖旧项"。
      //   可达性：ncwb 拿不到写回槽最多 1~2 拍（nc_gate 挡住新发射后 lane1 在
      //   1~2 拍内排空，slot1 恒可用），而一笔 nc 事务至少 4 拍 ⇒ 结构上不可达；
      //   本断言把它钉死（若将来 ncwb 加了更长等待，这里会立刻打停）。
      if (nc_done_v && !nc_done_store && !nc_done_atomic && ncwb_vld_q &&
          !ncwb_kill_q && !ncwb_use0 && !ncwb_use1 &&
          !(wb_dead_tag_i[ncwb_tag_q] || !ncwb_owner_ok))
        $error("lsu: ncwb completion overwritten before being consumed (I-210): old tag=%0d idx=%0d <- new tag=%0d idx=%0d t=%0t",
               ncwb_tag_q, ncwb_idx_q, nc_done_tag, nc_done_idx, $time);
    end
  end

  // =====================================================================
  // I-202 永久护栏：NC 响应的**归属**
  //   NC 通道是一笔在途、按 id 配对（memory.md §15：0=L1D fill、1=核心 NC、
  //   2=PTW probe）。三个不变量：
  //     A1 每个 id=1 的响应必须有在飞的原始请求（`nc_busy`）。没有在飞项却来了响应
  //        ⇒ 它会被静默丢弃（= 读数据丢失，I-202 现场：claim 读返回 0）；反过来，
  //        任何"无人认领的响应"都**不得**被别的 load 拿走 —— 这一点由完成侧
  //        A2 的 idx/tag 归属校验钉死（完成项的 idx/tag 必须等于请求发出时登记的）。
  //     A2 完成项的 (idx, tag) 必须与**发出请求当拍**登记的影子寄存器一致：数据/完成
  //        只能落到原始要求者（变异：把 nc_path 的 idx/tag 或响应 id 改错 ⇒ 打停）。
  //     A3 NC 访问必须完整落在自然对齐的单个 8 B 块内（off + nbytes <= 8、nbytes != 0）。
  //        越界/零尺寸会被 `lsu_load_align` **零填充**成 0 —— I-202 第二条线索
  //        （保持寄存器曾抄 AGU 的 `va[3:0]`，pa[3]=1 的读全被清零；变异见下）。
  // =====================================================================
  logic [ROB_W-1:0] ncown_tag_q;   // 发出请求当拍的 rob_tag 影子
  logic [6:0]       ncown_idx_q;   // 同上，LQ/SQ 索引
  logic [PA_W-1:0]  ncown_pa_q;    // 同上，PA（诊断打印用）

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ncown_tag_q <= '0;
      ncown_idx_q <= '0;
      ncown_pa_q  <= '0;
    end else if (nc_req_v && nc_req_r) begin
      ncown_tag_q <= nc_req_tag;
      ncown_idx_q <= nc_req_idx;
      ncown_pa_q  <= nc_req_pa;
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      // A1a：NC 消费者的认领面**只能**是 id==1 的响应（变异：把 demux 的 id 比较改错
      //      ⇒ 本条立刻打停）。L1D fill(0)/PTW probe(2)/posted 写(3) 一律不得被 NC 收。
      if (nc_l2_rsp_v && (l2_rsp_id_i != 4'h1))
        $error("lsu: NC path claimed a non-NC response (I-202): id=%h", l2_rsp_id_i);
      // A1b：id=1 响应必须有在飞请求（由 nc_path 的 busy 认领）
      //      id 映射含 L1D fill（`l2_rsp_id_o` 可发 0..15），其响应经 L1D 通道
      //      回流时 id 也可为 1；用 NC 侧的 rsp_valid 收窄到真正的 NC 通道。
      if (l2_rsp_valid_i && (l2_rsp_id_i == 4'h1) && !nc_busy &&
          !l1d_l2_rsp_v)
        $error("lsu: orphan NC response (id=1) with no in-flight NC request (I-202)");
      // A2：NC 完成必须由原始要求者认领（数据/完成不得落到别的 load/store）
      if (nc_done_v && ((nc_done_tag != ncown_tag_q) || (nc_done_idx != ncown_idx_q)))
        $error("lsu: NC completion not owned by its requester (I-202): pa=%h done tag=%0d idx=%0d / req tag=%0d idx=%0d",
               ncown_pa_q, nc_done_tag, nc_done_idx, ncown_tag_q, ncown_idx_q);
      // A3：NC 访问不得越出它的 8 B 块（否则被 lsu_load_align 零填充）
      //   I-202 闭环：越界访问现在在发射口就按 cause 4/6 trap（`cand_nc_blk_f`），
      //   所以本断言在本树上是**被硬件强制**的不变量，而不是"靠运气成立"的观察。
      if ((nc_req_v && nc_req_r) &&
          ((nc_req_nbytes == 4'd0) ||
           (({1'b0, nc_req_off} + {1'b0, nc_req_nbytes}) > 5'd8)))
        $error("lsu: NC access outside its natural 8 B block would be zero-filled (I-202): pa=%h off=%0d nb=%0d",
               nc_req_pa, nc_req_off, nc_req_nbytes);
      // A4（AMO 转发咬合，I-2/I-1）：整数 load 的转发命中不得选中"RMW 终值未落
      //   覆盖表"的 AMO 项——该项 SQ data 还是分配时的 rs2 操作数。旧实现两处
      //   都会踩中：① 覆盖表（ROB_W 定深）满时 sq_upd 静默丢弃 ⇒ 本断言在错误
      //   转发的 E1 CAM 拍报错（ISA_AMO 实测 t=64975000，早于 M1 错值提交 1 拍）；
      //   ② read-old 完成前后的转发窗口。sq_amo_pend 门控在位时本断言不可达。
      for (int l = 0; l < LANES; l++) begin
        if (e1_vld[l] && op_e1[l].is_load && !op_e1[l].fault && fwd_hit_e1[l] &&
            sq_amo_q[fwd_idx_e1[l]] && !sq_rmw_v[fwd_idx_e1[l]])
          $error("lsu: fwd hit on RMW-pending AMO entry (data=operand): lane=%0d ld_pc=%016x idx=%0d t=%0t",
                 l, op_e1[l].pc, fwd_idx_e1[l], $time);
      end
      // A5（AMO drain 咬合）：AMO 项 drain 时必须已拿到 RMW 终值，否则 drain 会
      //   把分配时 data（rs2 操作数）写进 L1D（ISA_AMO 实测 t=65795000 正是这
      //   样把操作数写穿内存）。覆盖记录按 SQ 逐项索引后结构上不可能再丢；把
      //   覆盖表回退成 ROB_W 定深时，本断言在该项 drain 拍首拍报错。
      if (sq_dr_v && sq_amo_q[sq_dr_i] && !sq_rmw_v[sq_dr_i])
        $error("lsu: AMO entry drains without recorded RMW result (would store operand): idx=%0d seq=%0d t=%0t",
               sq_dr_i, sq_dr_entry.seq, $time);
    end
  end
`endif

