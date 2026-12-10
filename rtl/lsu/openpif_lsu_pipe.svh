// =============================================================================
// openpif_lsu_pipe.svh — 流水寄存器
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：I1/E1/M1 各级 flop、bar/nc/CMO 状态寄存器与复位值
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §4
// @agent-caution 复位值与时序语义原样保留；不得引入新的可停顿点
// =============================================================================
  // =====================================================================
  // 流水寄存器
  // =====================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      e1_vld     <= '0;
      m1_vld     <= '0;
      canon_e1   <= '0;
      canon_m1   <= '0;
      canon_hi_e1 <= '0;
      canon_hi_m1 <= '0;
      fwd_hit_m1 <= '0;
      fwd_rpl_m1 <= '0;
      fwd_data_m1 <= '0;
      fwd_wait_m1 <= '0;
      ncwb_vld_q <= 1'b0;
      ncwb_kill_q <= 1'b0;
      ncwb_data_q <= '0;
      ncwb_err_q  <= 1'b0;
      ncwb_va_q   <= '0;
      ncreq_va_q  <= '0;
      ncld_va_q   <= '0;
      ncwb_tag_q <= '0;
      ncwb_dst_preg_q <= '0;
      ncreq_preg_q <= '0;
      ncwb_idx_q <= '0;
      ncld_pend_q <= 1'b0;
      ncld_pa_q   <= '0;
      ncld_off_q  <= '0;
      ncld_nbytes_q <= '0;
      ncld_uns_q  <= 1'b0;
      ncld_fp_q   <= 1'b0;
      ncld_tag_q  <= '0;
      ncld_dst_preg_q <= '0;
      ncld_idx_q  <= '0;
      ncld_lr_q   <= 1'b0;
      ncld_size_q <= '0;
      ncld_seq_q  <= '0;
      ncwb_pair_q <= 1'b0;
      ncreq_pair_q<= 1'b0;
      ncld_pair_q <= 1'b0;
      st_if_q     <= 1'b0;
      st_if_idx_q <= '0;
      st_if_part_q<= 1'b0;
      bar_pending_q <= 1'b0;
      bar_fence_q   <= 1'b0;
      bar_sync_q    <= 1'b0;
      bar_cmo_q     <= 1'b0;
      cmo_st_q       <= CMO_IDLE;
      cmo_kind_q     <= 2'b00;
      cmo_phase_q    <= 2'd0;
      cmo_qcnt_q     <= 2'd0;
      cmo_l1d_req_q  <= 1'b0;
      cmo_l1d_kind_q <= 2'b00;
      // I-120：AMO 队列的**有效位/等待标志**必须复位。它们经由
      //   `amo_busy = amo_q_v | amo_any_pipe | amo_order_q` 组合进 `issue_ready_o`，
      //   不复位时 VCS 4 态下 `amo_q_v=X` ⇒ `issue_ready_o=X` ⇒ 发射口冻结
      //   （ISA_IMAC 实测 `ready=xx ... amobusy=x(amo_q=x ...)`，Verilator 二态看不出来）。
      //   只复位有效位；`amo_q_op` 的数据字段随 `amo_q_v=0` 无关紧要。
      amo_q_v         <= 1'b0;
      // I-162：AMO 队列的**载荷**随有效位一起复位。原实现只复位 amo_q_v/
      //   amo_order_*，`amo_q_op`（lsu_op_t：amo_op/amo_aq/amo_rl/dst_preg/sq_idx/
      //   rob_tag/seq …）没有任何异步控制 —— 同一个 always_ff 里"有效位有复位、
      //   载荷没有"，DC 的 sequential mapping 会给这些 flop 造 reset 优先结构，
      //   报 "inferred with async set/reset / 无兼容库单元"（OPT-1233）与
      //   reconvergent clock/data（OPT-1216）。载荷只在 amo_q_v=1 时被消费，
      //   复位成 0 不改变架构语义（m2_amo/ISA_AMO 实测逐拍不变）。
      amo_q_op        <= '0;
      amo_wait_sq_q   <= 1'b0;
      amo_wait_sq_i_q <= '0;
      amo_wait_fill_q <= 1'b0;
      amo_order_q     <= 1'b0;
      amo_order_sq_q  <= '0;
      ncs_v_q         <= 1'b0;
      ncs_tag_q       <= '0;
      ncs_err_q       <= 1'b0;
      ncs_va_q        <= '0;
      sq_upd_q        <= '0;
      sc_probe_q      <= 1'b0;
      nc_atom_err_q   <= 1'b0;
      nc_atom_va_q    <= '0;
    end else begin
      // I1 -> E1（E1 保持时不动；flush 拍：被打死的年轻项不得进 E1）
      for (int l = 0; l < LANES; l++) begin
        if (i1_vld[l] && !fl_kill_i1[l]) begin
          op_e1[l]  <= i1_op[l];
          canon_e1[l]    <= canon_fault[l];
          canon_hi_e1[l] <= agu_vaddr_hi_i[l];
          e1_vld[l] <= 1'b1;
        end else if (!e1_hold[l]) begin
          e1_vld[l] <= 1'b0;
        end

        // E1 -> M1（E2 空级已删除，I-14：L1D 的 C 级响应正好落在 M1）
        //   被打死的项不得推进；LQ 槽已死的 load 同样不得推进。
        m1_vld[l]      <= e1_go[l] && !fl_kill_e1[l] && !slot_dead_e1[l];
        if (e1_go[l]) begin
          op_m1[l]       <= op_e1[l];
          canon_m1[l]    <= canon_e1[l];
          canon_hi_m1[l] <= canon_hi_e1[l];
          fwd_hit_m1[l]  <= fwd_hit_e1[l];
          fwd_rpl_m1[l]  <= fwd_rpl_e1[l];
          fwd_data_m1[l] <= fwd_data_e1o[l];
          fwd_wait_m1[l] <= fwd_wait_e1[l];
        end
      end

      // SQ 项的访问 VA 影子（nc store 的 mtval）：只在分配拍写，随索引复用覆盖。
      for (int l = 0; l < LANES; l++) begin
        if (sq_av[l] && sq_ar[l]) begin
          sq_va_q[issue_sq_idx_i[l]]  <= agu_va[l];
          sq_upd_q[issue_sq_idx_i[l]] <= cand[l].upd_en;
        end
      end

      // nc 请求登记：目的 preg 随请求走（nc 通路串行，单条在途），完成时由
      // ncwb 保持寄存器带走，避免完成拍再去猜 op_m1
      if (nc_req_v && nc_req_r) begin
        ncreq_preg_q <= nc_req_preg;
        ncreq_va_q   <= nc_req_va;
        ncreq_pair_q <= nc_req_pair;   // I-110：只是低半才置
        // I-171：LR 的保留信息随请求登记，响应拍据此建立保留位
        ncreq_is_lr_q <= nc_req_is_lr;
        ncreq_pa_q    <= nc_req_pa;
        ncreq_size_q  <= nc_req_size;
        ncreq_seq_q   <= nc_req_lr_seq;
      end

      // nc 完成 -> 保持寄存器（与 M1 共用写回槽）
      //   归属校验（与 `ncld_pend_q` 的 flush 守卫同源）：完成项的 uop 若已被
      //   flush（年轻于 flush tag），它的 LQ 项已不存在、目的 preg 也已回收——
      //   此时既不能完成 LQ（会触发 "complete idx not allocated"），更不能写
      //   PRF（会污染别的指令的新映射）。完成到达与 flush 同拍时用 `nc_done_tag`
      //   判；已在保持寄存器里的项用 `ncwb_tag_q` 判。
      //   优先级：新完成（本拍装载）> 在途项作废/消费。新完成与旧项处理同拍时，
      //   旧项在当拍仍按它自己的字段参与 `ncwb_use*`（组合），本拍末被新项覆盖。
      // 非缓存原子（AMO/SC）的完成没有 LQ 项，不走 ncwb（见下方原子挂起块）
      if (nc_done_v && !nc_done_store && !nc_done_atomic) begin
        if (sc_probe_q) begin
          // SC 的可达性探测读回来了：不写内存，SC 一律判失败；错误则在完成拍报
          //   cause 7（下一次注入的 M1 把 `nc_atom_err_q` 变成 access fault）。
          sc_probe_q   <= 1'b0;
          sc_nc_ok_q   <= 1'b1;
          sc_nc_succ_q <= 1'b0;
          if (nc_done_err) begin
            nc_atom_err_q <= 1'b1;
            nc_atom_va_q  <= ncreq_va_q;
          end
        end else begin
          ncwb_vld_q  <= 1'b1;
          ncwb_fp_q   <= nc_done_fp;
          ncwb_data_q <= nc_data;
          ncwb_err_q  <= nc_done_err;
          ncwb_va_q   <= ncreq_va_q;
          ncwb_tag_q  <= nc_done_tag;
          ncwb_dst_preg_q <= ncreq_preg_q;
          ncwb_pair_q     <= ncreq_pair_q;
          ncwb_idx_q  <= LQ_W'(nc_done_idx);
          ncwb_kill_q <= flush_valid_i && lsu_tag_younger(nc_done_tag, flush_tag_i);
        end
      end else begin
        // I-98：保持项所属的 rob_tag 已被 flush 作废（`wb_dead_tag_q`），或它占的
        //   LQ 槽已被新一代复用（tag 不匹配）⇒ 直接丢弃。只靠 `ncwb_kill_q`
        //   （完成到达与 flush 同拍才置位）会漏掉"完成早到、flush 晚到"的情形，
        //   那项会一直占着 `nc_gate` 并最终以旧代 dst_preg 播出（hello_world 的
        //   preg=261 STALE-READ）。
        if (ncwb_vld_q && (wb_dead_tag_i[ncwb_tag_q] || !ncwb_owner_ok)) begin
          ncwb_kill_q <= 1'b0;
          ncwb_vld_q  <= 1'b0;
        end else if (ncwb_vld_q && flush_valid_i &&
                     lsu_tag_younger(ncwb_tag_q, flush_tag_i)) begin
          ncwb_kill_q <= 1'b1;
        end
        if (ncwb_kill_q) begin
          ncwb_vld_q <= 1'b0;   // 已作废：释放 nc_gate，不再占用写回槽
        end
        if (ncwb_use0 || ncwb_use1) begin
          ncwb_vld_q <= 1'b0;
          ncwb_kill_q <= 1'b0;
        end
      end

      // ---- nc load 保持寄存器（B-15）------------------------------------
      // flush 掉更年轻的项时一并丢弃（它的 LQ 项已不存在，不能再发事务）。
      // I-641：这条丢弃**只对正在等待的项有意义**（`ncld_pend_q=1`）。旧写法不看
      //   `ncld_pend_q`，而 `ncld_tag_q` 在保持寄存器空时是**上一次的残留值**：
      //   一旦它"年轻于 flush 点"，本拍本该发生的 `nc_ld_cap` 捕获会被整条跳过。
      //   同一拍 `nc_ld_absorb`（m1.svh）已经把这笔 nc load 记成"被吸收"，于是
      //   请求既没进 nc_path、也没落保持寄存器、更不会重发 ⇒ `rpp=0/cmp=0/
      //   nc_gate=0`，LQ 项永挂（par-perf 67.64M 的 NC stack load 现场）。
      if (ncld_pend_q && flush_valid_i && lsu_tag_younger(ncld_tag_q, flush_tag_i)) begin
        ncld_pend_q <= 1'b0;
      end else if (nc_ld_cap) begin
        ncld_pend_q   <= 1'b1;
        ncld_pa_q     <= m1_nc_want[0] ? op_m1[0].pa      : op_m1[1].pa;
        ncld_va_q     <= m1_nc_want[0] ? op_m1[0].va      : op_m1[1].va;
        // I-202：保持寄存器的 `off` 必须是 **8 B 块内偏移**（= pa[2:0]），与直发口
        //   （`{1'b0, op_m1[..].pa[2:0]}`）以及 nc_path 的 I-3 契约同口径。
        //   `op_m1[..].off` 是 AGU 的 `va[3:0]`（含 bit3，供 16 B 窗口/字节使能使用）：
        //   直接抄进保持寄存器会让 `pa[3]=1` 的 NC 读得到 off=8..15，
        //   `lsu_load_align` 右移 64 bit 以上 ⇒ 合法读被**零填充**成 0
        //   （定时器 clear/int_status、UART、PLIC 等奇 8 B 块地址的读全部受影响）。
        ncld_off_q    <= m1_nc_want[0] ? {1'b0, op_m1[0].pa[2:0]}
                                       : {1'b0, op_m1[1].pa[2:0]};
        ncld_nbytes_q <= m1_nc_want[0] ? op_m1[0].nbytes  : op_m1[1].nbytes;
        ncld_uns_q    <= m1_nc_want[0] ? op_m1[0].uns     : op_m1[1].uns;
        ncld_fp_q     <= m1_nc_want[0] ? op_m1[0].is_fp   : op_m1[1].is_fp;
        ncld_tag_q    <= m1_nc_want[0] ? op_m1[0].rob_tag : op_m1[1].rob_tag;
        ncld_dst_preg_q <= m1_nc_want[0] ? op_m1[0].dst_preg : op_m1[1].dst_preg;
        ncld_idx_q    <= LQ_W'(m1_nc_want[0] ? op_m1[0].lq_idx : op_m1[1].lq_idx);
        ncld_pair_q   <= m1_nc_want[0] ? pair_lo_m1[0] : pair_lo_m1[1];
        ncld_lr_q     <= m1_nc_want[0] ? op_m1[0].is_lr : op_m1[1].is_lr;
        ncld_size_q   <= m1_nc_want[0] ? op_m1[0].size  : op_m1[1].size;
        ncld_seq_q    <= m1_nc_want[0] ? op_m1[0].seq   : op_m1[1].seq;
      end else if (ncld_pend_q && nc_req_r) begin
        ncld_pend_q <= 1'b0;   // 已被 nc_path 接受
      end

      // ---- L1D store 请求在途登记（B-14）--------------------------------
      if (st_req_fire) begin
        st_if_q      <= 1'b1;
        st_if_idx_q  <= sq_dr_i;
        st_if_part_q <= dr_part;
      end else if (l1d_st_done || l1d_st_miss) begin
        st_if_q <= 1'b0;       // 完成或未写（miss，由 drain 重试）
      end

      // ---- plain NC store 的写响应完成项 ---------------------------------
      //   `dr_nc_ack` 是本次 AXI 写（WLAST 的 B 应答）的最终应答：SQ 项被置
      //   `wb_ack`（不再重复写），本拍锁一个完成项给 ROB（OK 或 cause 7）。
      //   `ov_dr_hit`（AMO/SC）与 `is_sc` 的完成由 M1 / nc 原子通路负责，不在此列。
      //   I-NC-PATH-LAT：ncs 完成项在写响应拍锁存、随后才进 wb/ROB。锁存与播出之间
      //   该 SQ 项仍可能被更老指令的 flush 作废（陷阱/误预测/中断），而
      //   `wb_dead_tag_q` 只看当前代、tag 复用时死位会被清 ⇒ 若不按 flush 年龄
      //   当场丢弃，cause 7 会投到复用同 tag 的新一代指令上。判据与 SQ 的 `fl_c`
      //   同源：`lsu_tag_younger(tag, flush_tag)`。
      if (dr_nc_ack && !ov_dr_hit && !sq_dr_entry.is_sc && !sq_upd_q[sq_dr_i] &&
          !(flush_valid_i && lsu_tag_younger(sq_dr_entry.rob_tag, flush_tag_i))) begin
        ncs_v_q   <= 1'b1;
        ncs_tag_q <= sq_dr_entry.rob_tag;
        ncs_err_q <= nc_done_err;
        ncs_va_q  <= sq_va_q[sq_dr_i];
      end else if (ncs_v_q && (wb_dead_tag_i[ncs_tag_q] || ncs_use0 || ncs_use1 ||
                               (flush_valid_i && lsu_tag_younger(ncs_tag_q, flush_tag_i)))) begin
        ncs_v_q <= 1'b0;
      end

      // ---- AMO 队列 -----------------------------------------------------
      if (amo_q_v && flush_valid_i && lsu_tag_younger(amo_q_op.rob_tag, flush_tag_i)) begin
        amo_q_v <= 1'b0;
      end else if (amo_done_v[0]) begin
        amo_q_v <= 1'b0;
      end else if (amo_push) begin
        amo_q_v  <= 1'b1;
        amo_q_op <= amo_push_l0 ? i1_op[0] : i1_op[1];
      end

      // ---- 非缓存原子（I-170）与 LR/SC 跨 hart 保留（I-171）-------------
      if (m1_amo_disp && nc_req_v && nc_req_r) amo_wait_nc_q <= 1'b1;
      if (m1_sc_disp  && nc_req_v && nc_req_r) sc_nc_go_q    <= 1'b1;
      if (m1_sc_probe_disp && nc_req_v && nc_req_r) sc_probe_q <= 1'b1;
      if (nc_done_atomic) begin
        amo_wait_nc_q <= 1'b0;
        sc_nc_go_q    <= 1'b0;
        if (nc_done_sc) begin
          sc_nc_ok_q   <= 1'b1;
          sc_nc_succ_q <= ~nc_data[0];
        end else begin
          amo_nc_ok_q  <= 1'b1;
          if (!nc_done_err) begin
            amo_nc_old_q <= nc_data;
            amo_nc_new_q <= nc_done_new;
          end
        end
        if (nc_done_err) begin
          // AMO/SC 的总线响应错误：挂到下一次注入的 M1，以 cause 7 精确完成
          nc_atom_err_q <= 1'b1;
          nc_atom_va_q  <= ncreq_va_q;
        end
      end
      if (amo_done_v[0]) begin
        if (op_m1[0].amo_rd && op_m1[0].nc) amo_nc_ok_q <= 1'b0;
        if (op_m1[0].is_sc && op_m1[0].nc)  sc_nc_ok_q  <= 1'b0;
        // 被消费的错误完成项：清掉以免影响后续 AMO/SC
        if ((op_m1[0].amo_rd || op_m1[0].is_sc) && op_m1[0].nc)
          nc_atom_err_q <= 1'b0;
      end

      // ---- 更老 LR 的在飞追踪（I-171）----------------------------------
      //   置位：接受一条 LR（非异常）；清除：该 LR 完成（M1 或 NC 响应）或它被
      //   flush 冲刷（flush 点不比它老 ⇒ 它比 flush 点年轻，或在同一条上）。
      if ((accept_new[0] && u_is_lr[0] && !cand[0].fault) ||
          (accept_new[1] && u_is_lr[1] && !cand[1].fault)) begin
        lr_pend_q <= 1'b1;
        lr_tag_q  <= (accept_new[0] && u_is_lr[0]) ? i1_op[0].rob_tag : i1_op[1].rob_tag;
      end else if (lr_commit ||
                   (flush_valid_i && !lsu_tag_younger(flush_tag_i, lr_tag_q))) begin
        lr_pend_q <= 1'b0;
      end

      // ---- AMO 的等待标志（先清后置：同拍 ack 后立刻需要等新 store 时以置位胜出）
      if (l1d_fill_v) amo_wait_fill_q <= 1'b0;
      if (sq_dr_ack && (sq_dr_i == amo_wait_sq_i_q)) amo_wait_sq_q <= 1'b0;
      // 只有**可缓存** AMO 的读旧值依赖 L1D fill / store 转发；非缓存 AMO 的读旧值
      //   走 NC 通路（响应异步回来），这里的 `ld_rsp_*`/`fwd_*` 是别的 op 的残留，
      //   若照旧置 wait_fill/wait_sq 会永远等不到（nc 地址不会 fill）⇒ AMO 队列
      //   永久挡住新发射（I-170 实测：T3c 第一个 nc AMO 后整核停摆）。
      if (m1_vld[0] && op_m1[0].amo_rd && !op_m1[0].nc) begin
        if (fwd_rpl_m1[0]) begin
          amo_wait_sq_q   <= 1'b1;
          amo_wait_sq_i_q <= fwd_wait_m1[0];
        end
        if (ld_rsp_v[0] && ld_rsp_miss[0]) begin
          amo_wait_fill_q <= 1'b1;
        end
      end

      // ---- aq：本 AMO/SC 的存储写回应答前不放行更年轻 mem op（memory.md §9）
      if (flush_valid_i) begin
        amo_order_q <= 1'b0;
      end else if (sq_dr_ack && (sq_dr_i == amo_order_sq_q)) begin
        amo_order_q <= 1'b0;
      end else if (amo_push && (amo_push_l0 ? i1_op[0].amo_aq : i1_op[1].amo_aq)) begin
        amo_order_q    <= 1'b1;
        amo_order_sq_q <= amo_push_l0 ? i1_op[0].sq_idx : i1_op[1].sq_idx;
      end

      // 串行化请求
      if (fence_valid_i) begin
        bar_pending_q <= 1'b1;
        bar_fence_q   <= 1'b1;
      end
      if (sync_valid_i) begin
        bar_pending_q <= 1'b1;
        bar_sync_q    <= 1'b1;
      end
      // CustCmo：只在空闲时采样 kind 并进入 DRAIN。`!bar_cmo_q` 防重入 ——
      //   bar_done 那一拍 ex_sys 的 req 仍为高，不能把它当成一条新 CMO。
      if (cmo_valid_i && !bar_cmo_q) begin
        bar_pending_q  <= 1'b1;
        bar_cmo_q      <= 1'b1;
        cmo_kind_q     <= cmo_kind_i;
        // kind=00 防御：当作纯屏障（保持旧退化口径），绝不发出一条多余的全表
        //   invalidate（core_top 保证 cmo_valid 时 kind≠0，这里只兜底误接）。
        cmo_st_q       <= (cmo_kind_i == 2'b00) ? CMO_QUIET : CMO_DRAIN;
        cmo_phase_q    <= 2'd0;
        cmo_qcnt_q     <= 2'd0;
        cmo_l1d_req_q  <= 1'b0;
        cmo_l1d_kind_q <= 2'b00;
      end

      // ---- CustCmo 三态序列（DRAIN → EXEC → QUIET → DONE）-------------
      //   EXEC 内按段串行：clean 段（call）→ 空 1 拍 → 扫表段（iall）。
      //   ciall = 两段都跑；call = 只 clean；iall = 只扫表。
      //   对 L1D 的 req 是**寄存器**输出，且两段之间必须撤销 ≥1 拍（L1D 用
      //   "req 电平 + kind 采样在 IDLE 拍"的协议，撤销让它的状态机回 IDLE）。
      case (cmo_st_q)
        CMO_IDLE: begin
          cmo_l1d_req_q <= 1'b0;
        end
        CMO_DRAIN: begin
          // bar_done_base 的判据 = 已退休 store 全部写回 + LQ 屏障感知排空 +
          //   LSU 流水/nc 通路/L1D MSHR 全空。此后不再有更老的访存。
          cmo_l1d_req_q <= 1'b0;
          if (bar_done_base) begin
            cmo_phase_q <= cmo_need_clean ? 2'd0 : 2'd2;
            cmo_st_q    <= CMO_EXEC;
          end
        end
        CMO_EXEC: begin
          if (cmo_phase_q == 2'd0) begin
            // ---- call 段：clean（脏行写回下一级，行保持有效）----
            cmo_l1d_req_q  <= 1'b1;
            cmo_l1d_kind_q <= 2'b01;
            if (cmo_l1d_req_q && l1d_cmo_done) begin
              cmo_l1d_req_q <= 1'b0;               // 撤销，L1D 回 IDLE
              if (cmo_need_inval) begin
                cmo_phase_q <= 2'd1;
              end else begin
                cmo_st_q   <= CMO_QUIET;
                cmo_qcnt_q <= 2'd0;
              end
            end
          end else if (cmo_phase_q == 2'd1) begin
            // ---- 段间空拍：让 L1D 观测到 req=0 并回 IDLE ----
            cmo_l1d_req_q <= 1'b0;
            cmo_phase_q   <= 2'd2;
          end else begin
            // ---- iall 段：逐 set 置 INVALID（不写回）----
            cmo_l1d_req_q  <= 1'b1;
            cmo_l1d_kind_q <= 2'b11;
            if (cmo_l1d_req_q && l1d_cmo_done) begin
              cmo_l1d_req_q <= 1'b0;
              cmo_st_q      <= CMO_QUIET;
              cmo_qcnt_q    <= 2'd0;
            end
          end
        end
        CMO_QUIET: begin
          // 4 拍静默：L1D 的 done 已在 req 撤销后回 0，这里等最后一个写回/无效化
          //   在 L2 侧落定，再抬高 cmo_done_o（顺序语义的收尾）。
          cmo_l1d_req_q <= 1'b0;
          if (cmo_qcnt_q == 2'd3) cmo_st_q <= CMO_DONE;
          cmo_qcnt_q <= cmo_qcnt_q + 2'd1;
        end
        CMO_DONE: begin
          // bar_done 在本态成立（`cmo_op_done`），下面的 bar_done 分支清序列
        end
        default: cmo_st_q <= CMO_IDLE;
      endcase

      if (bar_done) begin
        bar_pending_q  <= 1'b0;
        bar_fence_q    <= 1'b0;
        bar_sync_q     <= 1'b0;
        bar_cmo_q      <= 1'b0;
        cmo_st_q       <= CMO_IDLE;
        cmo_phase_q    <= 2'd0;
        cmo_qcnt_q     <= 2'd0;
        cmo_l1d_req_q  <= 1'b0;
        cmo_l1d_kind_q <= 2'b00;
      end

      // flush：清年轻项（优先于同拍更新）。E1/M1 的清除与上面的传递门控用的是
      // 同一组 `fl_kill_*` 判据，故"清掉本拍 vld"与"不许往前搬"不会脱节。
      //
      // 但清除**不得覆盖同一拍搬进来的新项**：`fl_kill_m1` 描述的是**旧** M1 项，
      // 若本拍 E1 有一条更老的项要搬进 M1，它必须先于清除生效（反之旧项被杀会把
      // 新项一起抹掉）。旧写法在 flush 与推进同拍时把保留项静默丢弃 —— 实测
      // flush tag=243 与 store tag=242 的 E1→M1 同拍，store 从流水里消失，
      // SQ/ROB 项永不完成（I-26d：head 242 @0x800034c4）。两级都加"有搬入则不
      // 用旧项的 kill 结果清 vld"。
      if (flush_valid_i) begin
        for (int l = 0; l < LANES; l++) begin
          if (fl_kill_e1[l] && !(i1_vld[l] && !fl_kill_i1[l])) e1_vld[l] <= 1'b0;
          if (fl_kill_m1[l] && !(e1_go[l] && !fl_kill_e1[l])) m1_vld[l] <= 1'b0;
          // LQ 槽已死：无论 tag 判据如何，该级的 load 都必须消失（否则它会在
          // 下一拍照常完成一个已释放的槽）。同样不得覆盖本拍搬入的更新项。
          if (slot_dead_e1[l] && !(i1_vld[l] && !fl_kill_i1[l])) e1_vld[l] <= 1'b0;
          if (slot_dead_m1[l] && !(e1_go[l] && !fl_kill_e1[l] && !slot_dead_e1[l]))
            m1_vld[l] <= 1'b0;
        end
      end
    end
  end









