// =============================================================================
// openpif_lsu_arb.svh — 发射 ready 与 I1 预仲裁
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：结构空位、发射 ready、D-1 别名检查、I1 预仲裁与 E1 寄存器改写
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §7
// @agent-caution I1 是唯一可停顿点（I-2）；i1_op 必须取预仲裁源，不能用 L1D 授权后源
// =============================================================================
  // =====================================================================
  // 结构空位 + 发射 ready
  // =====================================================================
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      room[l] = 1'b1;
      // 只有本拍真的有一条 op 时才看它的索引/类型；valid=0 时 uop 与索引是无关值，
      // 不得让上一拍残留的索引把 ready 拉低。
      if (issue_valid_i[l] && u_is_load[l]) begin
        // alloc_ready 由 LQ 按 dispatch 给的 lq_idx 检查真实空闲位
        room[l] = room[l] && lq_ar[l];
      end
      if (issue_valid_i[l] && u_is_store[l]) begin
        room[l] = room[l] && sq_ar[l];
      end
      // AMO/LR/SC 独占发射：同拍两条 AMO 只放 lane0；SC 的写回/SQ 回填只有 lane0 一套
      // SC 也占 AMO 队列（I-171）：同拍只允许一条 AMO/SC 进队列
      if (u_is_amo[l] || u_is_sc[l]) begin
        room[l] = room[l] && !amo_busy && !(l == 1 && (u_is_amo[0] || u_is_sc[0]));
      end
      if (u_is_sc[l] && l == 1) begin
        room[l] = 1'b0;
      end
      // I-131：IA/IB（基址回写）独占 —— 至多一条在 LSU 流水/保持寄存器里，
      //   保证 1 项保持寄存器够用（不会覆盖），代价是该形态按拍串行。
      if (issue_valid_i[l] && u_is_upd[l]) room[l] = room[l] && !upd_busy;
    end
  end

  // AMO/SC 独占窗口：从接受（amo_q_v）到完成（AMO 读旧值 / SC 判成败离开 M1）。
  //   SC 的注入 copy 没有 amo_rd（要保留 is_sc），所以这里按 `is_sc` 一起数，
  //   否则同一 SC 会在 E1 空的每拍被重复注入（与 AMO 的 3 份副本同源）。
  assign amo_any_pipe = (e1_vld[0] && (op_e1[0].amo_rd || op_e1[0].is_sc)) ||
                        (m1_vld[0] && (op_m1[0].amo_rd || op_m1[0].is_sc)) ||
                        (e1_vld[1] && (op_e1[1].amo_rd || op_e1[1].is_sc)) ||
                        (m1_vld[1] && (op_m1[1].amo_rd || op_m1[1].is_sc));
  assign amo_busy = amo_q_v | amo_any_pipe | amo_order_q;

  // E1 接受新 op 的条件：空，或本拍放行（`e1_go`，op 进 M1 后寄存器腾空）。
  // 被停住（`e1_hold`：nc 通路忙）的 op 必须原地保持——把 hold 当成 free 会让
  // 下一拍的新 op 覆盖掉它，LQ 项永久悬空（B-12）。load 不再在 E1 停（I-14：
  // 停顿点前移到 I1 的 `issue_ready`）。
  assign e1_free[0] = ~e1_vld[0] | e1_go[0];
  assign e1_free[1] = ~e1_vld[1] | e1_go[1];

  // RVV S3：向量占用窗口（`vec_blk`）内不受理新标量访存；默认档恒 0。
  assign new_ok[0] = room[0] && e1_free[0] && !bar_pending_q && !lq_blk &&
                     !nc_gate && !amo_busy && !vec_blk;
  assign new_ok[1] = room[1] && e1_free[1] && !bar_pending_q && !lq_blk &&
                     !nc_gate && !amo_busy && !vec_blk;

  // I-104：发射口只在**翻译结果可用**时受理（命中同拍；未命中/DTLB 在途期间
  //   不发 ready，IQ 保持该 op 与操作数 ⇒ DTLB 要求的 VA 稳定由 IQ 保证）。
  //   lane0 在重放候选在途时不收新指令（同一 lane 只有一个来源）。
  //   lane1 的 store 在同拍 lane0 占住 DTLB 的唯一 store 端口时压后一拍（§3.6）；
  //   lane1 也不得与 lane0 同拍都是 nc（nc 通路单笔在途，见 I-74 的同一约束）。
  // I-14：`pre_ok` 是**不含 L1D 授权、不含 issue_valid** 的受理判据 ——
  //   不含授权是为了能在 I1 拍就发 L1D 请求而不成环；不含 valid 是因为
  //   `issue_ready` 在无 op 时不得被请求/授权拖低（IQ 用 ready 观测反压，
  //   契约与原实现一致：ready 只看结构空位与阻塞源）。
  // ---- D-1：I1 的 load↔store 别名检查（`SO_FASTPATH=0` 时完全不存在）----
  //   把"只有 Issued store 地址"升级为"已知地址"（含 dispatch 期早期写入的项）
  //   之后，才可能把 `openpif_iq` 的 `STORE_ORDER` 保守门旁路掉；两者必须同波。
  logic [1:0] so_alias_blk;
  generate
    if (openpif_params_pkg::SO_FASTPATH) begin : g_so_alias
      logic [1:0] so_chk_v;
      always_comb begin
        for (int l = 0; l < 2; l++) begin
          // 读者判据与 IQ 的 STORE_ORDER 同源：load，或 AMO/LR/SC 的"读旧值"拍（I-82）
          so_chk_v[l] = issue_valid_i[l] && (!cand[l].is_store || cand[l].amo_rd) &&
                        !(l == 0 && (rpl_cand || amo_pre));
        end
      end
      for (genvar gl = 0; gl < 2; gl++) begin : g_lane
        openpif_so_alias #(.MODE(openpif_params_pkg::SO_ALIAS_MODE)) u_so_alias (
            .ead_valid_i  (sq_ead_valid),
            .ead_off_i    (sq_ead_off),
            .ead_nbytes_i (sq_ead_nbytes),
            .ead_seq_i    (sq_ead_seq),
            .ead_xpage_i  (sq_ead_xpage),
            .ld_v_i       (so_chk_v[gl]),
            .ld_seq_i     (cand[gl].seq),
            .ld_off_i     (cand[gl].pa[11:0]),
            .ld_nbytes_i  (cand[gl].is_pair ? 5'd16
                                            : {1'b0, lsu_size_bytes(cand[gl].size)}),
            .block_o      (so_alias_blk[gl])
        );
      end
    end else begin : g_no_alias
      assign so_alias_blk = '0;
    end
  endgenerate

  // I-210：lane1 不得与 lane0 同拍都是 nc（nc 通路单笔在途，见 I-4/I-74）。
  //   判据必须用**lane0 真正注入的那条 op**（`i1_vld[0] && i1_op[0].nc`），而不是
  //   IQ 候选 `cand[0]`：lane0 的注入来自 LQ 重放（`rpl_cand`）或 AMO 读旧值
  //   （`amo_pre`）时 `pre_ok[0]=0`/`issue_valid_i[0]=0`，旧判据整条失效 ⇒ 两条
  //   nc load 同拍进 E1、同拍到 M1，窄路只认 lane0，lane1 的请求凭空消失
  //   （par-perf 65.4M 的 LQ 悬空）。重放注入确实可能是 nc load：I-93 的
  //   "等更老 nc store wb_ack" 就是靠 LQ 重放完成的。
  assign pre_ok[0] = new_ok[0] && !rpl_cand && tlb_ok[0] &&
                     !(openpif_params_pkg::SO_FASTPATH && so_alias_blk[0]);
  assign pre_ok[1] = new_ok[1] && tlb_ok[1] &&
                     !(openpif_params_pkg::SO_FASTPATH && so_alias_blk[1]) &&
                     !(issue_valid_i[1] && tlb_store_busy && u_is_store[1]) &&
                     !(issue_valid_i[1] && cand[1].nc && i1_vld[0] && i1_op[0].nc);

  // 真实受理 = valid ∧ pre_ok ∧ 授权；ready 在 valid=0 时等于 pre_ok。
  assign issue_ready_o[0] = pre_ok[0] && (!issue_valid_i[0] || ld_gnt_ok[0]);
  assign issue_ready_o[1] = pre_ok[1] && (!issue_valid_i[1] || ld_gnt_ok[1]);

  assign accept_new[0] = issue_valid_i[0] && pre_ok[0] && ld_gnt_ok[0];
  assign accept_new[1] = issue_valid_i[1] && pre_ok[1] && ld_gnt_ok[1];

`ifndef SYNTHESIS
  // ---- I-577 取证：落位事件的"代"是否已死（wb_dead_tag = I-98 的死代判据）----
  int unsigned n_alloc, n_alloc_dead;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin n_alloc <= 0; n_alloc_dead <= 0; end
    else begin
      for (int l = 0; l < 2; l++) begin
        if (lq_av[l] && lq_ar[l]) begin
          n_alloc <= n_alloc + 1;
          if (wb_dead_tag_i[issue_uop_i[l].rob_tag]) n_alloc_dead <= n_alloc_dead + 1;
        end
        if (sq_av[l] && sq_ar[l]) begin
          n_alloc <= n_alloc + 1;
          if (wb_dead_tag_i[issue_uop_i[l].rob_tag]) n_alloc_dead <= n_alloc_dead + 1;
        end
      end
    end
  end
  final $display("[I-577 SUMMARY] lsx_alloc=%0d of_which_dead_tag=%0d (%.2f%%)",
                 n_alloc, n_alloc_dead,
                 (n_alloc == 0) ? 0.0 : (100.0 * n_alloc_dead) / n_alloc);
`endif

  // I-576：落位事件 = `alloc_valid & alloc_ready`（与 lq/sq 内 `mem_wr_en` 同源）+ 该 uop 的 tag
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      lq_alloc_evt_o[l] = lq_av[l] && lq_ar[l];
      lq_alloc_idx_o[l] = issue_lq_idx_i[l];
      lq_alloc_tag_o[l] = issue_uop_i[l].rob_tag;
      sq_alloc_evt_o[l] = sq_av[l] && sq_ar[l];
      sq_alloc_idx_o[l] = issue_sq_idx_i[l];
      sq_alloc_tag_o[l] = issue_uop_i[l].rob_tag;
    end
  end

  assign lq_av[0] = accept_new[0] && u_is_load[0];
  assign lq_av[1] = accept_new[1] && u_is_load[1];
  assign sq_av[0] = accept_new[0] && u_is_store[0];
  assign sq_av[1] = accept_new[1] && u_is_store[1];

  // store/AMO 的 SQ 项 fault 标记与 `cand.fault` 同口径（跨 4 KiB 的普通 store 在
  // MM=1 时不 fault，drain 期按 `dr_cross` 拆两拍；AMO/SC 仍 fault）。
  assign sq_alloc_fault[0] = cand[0].fault;
  assign sq_alloc_fault[1] = cand[1].fault;

  // =====================================================================
  // I1：预仲裁源 + 改写（同时驱动 E1 寄存器与 **本拍** L1D tag 口请求）
  // =====================================================================
  // I-14：`i1_op` 必须由**预仲裁**（不含 L1D 授权）源构造，因为 L1D 请求就在
  //   这一拍用它的 PA/off/nbytes 发出，而授权又回头决定本拍是否真的受理。
  //   优先级与真实仲裁一致：AMO 读出 > LQ 重放 > 新发射（后者已被 `!rpl_cand`
  //   与 `!amo_busy` 排除）；`i1_vld` 仍是**真实**受理结果，只用于落寄存器。
  lsu_op_t i1_op [1:0];
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      i1_op[l] = cand[l];
    end
    if (amo_pre) begin
      i1_op[0] = amo_rd_op;
    end else if (rpl_cand) begin
      i1_op[0] = rpl_op;
    end
    src_pre_v[0] = amo_pre | (rpl_cand && tlb_ok[0]) | (issue_valid_i[0] && pre_ok[0]);
    src_pre_v[1] = issue_valid_i[1] && pre_ok[1];

    // ---- I-110：成对 load（`th.ldd`）的第二遍改写 ---------------------------
    //   pass1（低半）在 M1 把数据写进 `dst_preg` 并置 `pair_hi_q[lq_idx]`、请求重发；
    //   重发再次到达 I1 时 `pair_hi_q=1` ⇒ 这里把 op 改成**高半**：VA +8（PA/off
    //   由下面的 DTLB 落地块按新 VA 重新给出）、目的 preg 换成 `dst_preg2`，其余
    //   （宽度 8 B、uns、LQ 索引）不变。M1 因此按普通 load 完成第二笔。
    for (int l = 0; l < LANES; l++) begin
      if (src_pre_v[l] && i1_op[l].is_replay && i1_op[l].is_pair &&
          !i1_op[l].amo_rd && pair_hi_q[i1_op[l].lq_idx]) begin
        // 第二个元素在 +elem（2×64 对 = 8、2×32 对 = 4），不是固定 8
        i1_op[l].va       = i1_op[l].va + VA_W'(lsu_size_bytes(i1_op[l].size));
        i1_op[l].nbytes   = 4'(lsu_size_bytes(i1_op[l].size));
        i1_op[l].dst_preg = i1_op[l].dst_preg2;
      end
    end

    // ---- I-100b：跨 4 KiB 页 load 的逐半改写 --------------------------------
    //   I1 是唯一能改 op 字段的非停止点。命中 split 槽 ⇒ 高半（pass2）：地址改到
    //   下一页页首、宽度改成剩余字节；否则是低半（pass1）：宽度截到页尾。两种都
    //   把 `cross4k` 置位，M1 用它区分"拆分 load"。
    for (int l = 0; l < LANES; l++) begin
      if (mm_i && src_pre_v[l] && i1_op[l].is_load && !i1_op[l].fault &&
          !i1_op[l].nc && !i1_op[l].amo_rd && !i1_op[l].is_fp && !i1_op[l].is_pair) begin
        automatic logic [X4K_N-1:0] hv = x4k_hit_vec(i1_op[l].lq_idx,
                                                      i1_op[l].rob_tag,
                                                      i1_op[l].seq);
        if (hv != '0 && i1_op[l].is_replay) begin
          automatic logic [2:0] k = x4k_first_hit(hv);
          automatic logic [3:0] nlo = x4k_nlo_q[k];
          // I-104：高半的地址必须按**下一页页首的 VA** 重新翻译（VA 相邻的两页
          //   可以映射到不连续的 PA），所以这里只改 VA/宽度，PA 由下面的
          //   “DTLB 翻译结果落到 op”块写；旧的 `pa+1` 只在恒等映射时成立。
          i1_op[l].va      = {i1_op[l].va[VA_W-1:12] + 1'b1, 12'h000};
          i1_op[l].off     = 4'd0;
          i1_op[l].nbytes  = 4'(lsu_size_bytes(i1_op[l].size) - nlo);
          i1_op[l].cross4k = 1'b1;
        end else if (x4k_cross(i1_op[l].pa, lsu_size_bytes(i1_op[l].size))) begin
          i1_op[l].nbytes  = x4k_nlo(i1_op[l].pa, lsu_size_bytes(i1_op[l].size));
          i1_op[l].cross4k = 1'b1;
        end
      end
    end

    // ---- 重放项必须按**当前** MM/页边界重算故障判定 -------------------------
    //   `rpl_op` 是从 LQ payload 重建的，`fault` 被硬置 0；若一条 load 先投机执行
    //   一次（那时 `mxstatus.MM` 还没更新/或没判非对齐），之后走 LQ 重发，就会把
    //   `misaligned && !MM` 的 cause 4 丢掉（i100_unalign 位[1] 实测：同一 pc 在
    //   I1 出现 5 次，前 4 次 fault=0，只有新发那次 fault=1，M1 却只看到 A2 的
    //   store 异常）。这里按 (pa, size, MM, nc) 重算，AMO 读旧值拍不参与（它的
    //   `pa` 来自 amo_q 而 AGU 输入不是它）。
    for (int l = 0; l < LANES; l++) begin
      if (src_pre_v[l] && i1_op[l].is_replay && !i1_op[l].amo_rd) begin
        automatic logic [3:0] nb = 4'(lsu_size_bytes(i1_op[l].size));
        // I-202：与 `cand_nc_blk_f` 同口径 —— NC 访问越出它的 8 B 块即 cause 4/6。
        //   `pa[2:0]` 是页内偏移，翻译不变，所以用 LQ 里存的（旧）PA 判定无碍；
        //   不重算会让“新发那拍 fault=1”的项在重发时把故障丢掉，然后照样把
        //   越界请求打进 nc_path（= 零填充数据 + 断言打停）。
        automatic logic nc_blk_bad = i1_op[l].nc &&
                                     (({1'b0, i1_op[l].pa[2:0]} + {1'b0, nb}) > 5'd8);
        i1_op[l].fault     = agu_misalign[l] || nc_blk_bad ||
                             (x4k_cross(i1_op[l].pa, nb) &&
                              (!mm_i || i1_op[l].nc));
        i1_op[l].exc_cause = i1_op[l].is_store ? EXC_STORE_MISALIGN
                                               : EXC_LOAD_MISALIGN;
        i1_op[l].exc_tval  = i1_op[l].va;
      end
    end

    // ---- I-104：DTLB 翻译结果落到重放 op（本地故障优先）--------------------
    //   重放的 PA 必须按**本拍**的 VA 重新翻译（分页下 LQ 里存的 PA 可能来自
    //   另一份页表/已被 sfence 换掉；sfence 会 flush LQ，但按 VA 重译是唯一
    //   与 I1 组合翻译同源的来源）。翻译故障与本地故障取“或”，本地优先。
    for (int l = 0; l < LANES; l++) begin
      if (src_pre_v[l] && i1_op[l].is_replay && !i1_op[l].amo_rd &&
          tlb_need[l] && tlb_ok[l]) begin
        i1_op[l].pa = tlb_pa[l];
        if (!i1_op[l].fault && (tlb_fault[l] != MMU_OK)) begin
          i1_op[l].fault     = 1'b1;
          i1_op[l].exc_cause = exc_cause_e'(tlb_cause[l]);
          i1_op[l].exc_tval  = tlb_tval[l];
        end
      end
      // I-110：成对 load 第二遍的窗口偏移必须跟着**高半的新 PA**（LQ 里存的是
      //   低半 PA 的低 4 位；8 B 对齐时它与高半恰好差 8）。
      if (src_pre_v[l] && i1_op[l].is_load && i1_op[l].is_pair && !i1_op[l].amo_rd &&
          pair_hi_q[i1_op[l].lq_idx]) begin
        i1_op[l].off = i1_op[l].pa[3:0];
      end
    end
  end

  assign i1_vld[0] = amo_go | rpl_go | accept_new[0];
  assign i1_vld[1] = accept_new[1];

  assign lq_disp_v = rpl_go;
  assign lq_disp_i = lq_rpl_i;

