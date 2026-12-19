// =============================================================================
// openpif_lsu_cand.svh — 新发射候选与 DTLB 前端
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：新发射候选 op、LQ/SQ 落位用的 nc/mmio、NC 8 B 块容纳性、DTLB 翻译前端
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/interface.md §3
// @agent-caution PA 一律来自 DTLB（I-104）；Bare 模式零扩展 VA，不得回退为直通
// =============================================================================
  // =====================================================================
  // 新发射候选 op
  // =====================================================================
  // LQ/SQ 落位用的 nc/mmio（与 cand 同源，含 PMA 译码结果；声明已在子模块实例之前）
  assign cand_nc   = {cand[1].nc,   cand[0].nc};
  assign cand_mmio = {cand[1].mmio, cand[0].mmio};

  // 翻译后 PA 的 sysmap 命中（只用于「非对齐 NC 访问」的异常优先级）：
  //   ACT `Sv_Exceptions*_test4_*` 的参考模型在 MISALIGNED_LDST_EXCEPTION_PRIORITY=low
  //   下，对**未映射 PA** 的非对齐访问报 access fault（5/7）而不是 misalign（4/6）。
  //   这里按翻译后的 PA 查同一张 sysmap：未命中 ⇒ 让 access fault 优先。
  logic [1:0] xlate_pma_hit;

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      cand[l]           = '0;
      cand[l].valid     = issue_valid_i[l];
      cand[l].is_fp     = u_is_fp[l];
      cand[l].is_load   = u_is_load[l];
      cand[l].is_store  = u_is_store[l];
      cand[l].is_sc     = u_is_sc[l];
      cand[l].is_lr     = u_is_lr[l];
      cand[l].amo_rd    = 1'b0;
      cand[l].amo_aq    = issue_uop_i[l].amo_aq;
      cand[l].amo_rl    = issue_uop_i[l].amo_rl;
      cand[l].amo_op    = issue_uop_i[l].amo_op;
      // nc/mmio：I-104 起由 DTLB 的**翻译后 PA** 属性（PMA + PBMT 合成的 attr）
      // 决定；`issue_unc_i`/`issue_mmio_i` 保留为解码侧的显式 PBMT 覆盖。
      //   attr = {cacheable, uncached, io, idempotent, shareable, wa}
      //          attr[5]   attr[4]  attr[3] attr[2]     attr[1]    attr[0]
      // nc   = 非可缓存（attr[5]=0）
      //   mmio = io（attr[3]），或「不可缓存且不幂等」（attr[4] & ~attr[2]）
      //          —— 后者覆盖「强序但非 io」的 sysmap 段（旧口径的 so=1）
      // `I-ACT-SV39-OBS`：DTLB 的属性在 **fill 时按页基址**缓存（A-230/X-02），
      //   跨段超级页内的 Device 子页因此可能拿到基址段的 cacheable 属性。这里
      //   叠加 LSU 侧对**翻译后 PA** 的 sysmap 复核（`pa_pma_*`，见 iss.svh）：
      //   单向加强，只会多判 nc，不会把 nc 判回可缓存。
      cand[l].nc        = issue_unc_i[l] | ~tlb_attr[l][5] | pa_pma_nc[l];
      cand[l].mmio      = issue_mmio_i[l] | tlb_attr[l][3] |
                          (tlb_attr[l][4] & ~tlb_attr[l][2]) | pa_pma_mmio[l];
      cand[l].pc        = issue_uop_i[l].pc;
      cand[l].rob_tag   = issue_uop_i[l].rob_tag;
      cand[l].dst_preg  = issue_uop_i[l].dst_preg[0];
      // I-110：成对 load（`th.ldd`）的第二目的 —— `dst_preg[1] != 0` 是 rename 给的
      //   唯一判据（非成对指令恒 0，见 `openpif_rename`）。`rd2 == x0` 时 rename 不
      //   分配第二 preg ⇒ 这里判成单目的，只做一笔 8 B 读（ISA 语义：丢弃高半）。
      cand[l].dst_preg2 = issue_uop_i[l].dst_preg[1];
      cand[l].is_pair   = u_is_pair_ld[l];
      cand[l].va        = agu_va[l];
      // PA 一律来自 DTLB（Bare 模式 = 零扩展 VA；分页 = 翻译结果）。本地故障的 op
      // 不会访存，PA 只是占位。
      cand[l].pa        = tlb_need[l] ? tlb_pa[l] : {{(PA_W-VA_W){1'b0}}, agu_va[l]};
      cand[l].size      = 2'(issue_uop_i[l].mem_size);
      cand[l].uns       = issue_uop_i[l].mem_unsigned;
      cand[l].nbytes    = agu_nbytes[l];
      cand[l].off       = agu_off[l];
      // FP store 数据来自 FP PRF 读口（本拍至多一条 FP store，见模块头 I-8）；
      // 整数 store 用发射端带来的 `issue_sdata_i`。
      // **索引形态的整数 store**（CustMemIdx `srb/srh/srw/srd`，I-135）：`issue_sdata_i`
      //   这一拍装的是**索引**（rs2，喂 AGU），要写进内存的**数据**（rd 域 → rename 的
      //   rs3 → PRF 第三读口）在 `issue_sidx_i`。两者混用会把索引值当数据存进去
      //   （或反之），m3_xt 段 6 的 w7（索引 store 校验和）会立刻暴露。
      cand[l].sdata     = u_is_fp[l] ? fp_st_data_i
                                    : (u_is_idx_store[l] ? issue_sidx_i[l]
                                                         : issue_sdata_i[l]);
      // I-110 成对 store（`sdd/swd`）：第一笔被存值 = `issue_sdata_i`（decode 的 rs2 = rd1），
      //   第二笔 = `issue_sidx_i`（第三读口 = rd2）。`rd2 == x0` 时 rename 把
      //   `src_preg[2]` 填 0 ⇒ 该读口本拍可能被**另一条 lane** 的第三源占用，
      //   因此必须用 `src_preg[2] != 0` 判有效性，否则会把别人的值当 rd2 写进内存。
      //   （`rd2 == x0` 的 ISA 语义是"第二笔写 0"，不是"不写"。）
      cand[l].sdata2    = (u_is_pair_st[l] && (issue_uop_i[l].src_preg[2] != '0))
                          ? issue_sidx_i[l] : 64'd0;
      cand[l].is_pair_store = u_is_pair_st[l];
      // I-131：基址回写的**值**在 I1 一次算好（不是 PA）：
      //   IB：新基址 = 本次访问地址（AGU 已经把增量加进 va）
      //   IA：新基址 = 旧基址 + 增量（va 就是旧基址）
      // `dst_preg2 != 0` 才真的写（rs1==x0 / rs1==rd 时 rename 不分配）。
      cand[l].upd_en    = u_is_upd[l] && (issue_uop_i[l].dst_preg[1] != '0);
      cand[l].upd_val   = VA_W'(u_upd_ia[l] ? (agu_va[l] + u_upd_inc[l][VA_W-1:0])
                                            : agu_va[l]);
      cand[l].seq       = (l == 0) ? seq0 : seq1;
      cand[l].cross4k   = agu_x4k[l];
      cand[l].misalign  = agu_misalign[l];
      // I-100b：跨 4 KiB 页在 **MM=1 且非原子、非 nc、非 FP** 时可拆两拍完成（见
      //   下方 split 机制）；其余情形（MM=0 / AMO/LR/SC / nc-Device / FP）仍 trap。
      //   非跨页的非对齐整数访问始终允许（宽松实现，memory.md §11）。
      // I-104：TLB 故障与本地故障取“或”（fault 位本身与优先级无关）。
      // I-216：PMP 拒绝并入同一口径。
      cand[l].fault     = cand_local_fault[l] ||
                          (tlb_need[l] && tlb_ok[l] && (tlb_fault[l] != MMU_OK)) ||
                          cand_nc_blk_f[l] ||
                          cand_pmp_f[l];
      // memory.md §11：LR 是**取数**型原子访问 ⇒ 非对齐报 cause 4（load misaligned）；
      // AMO（RMW）与 SC 是写型 ⇒ cause 6（store misaligned）。旧实现按
      // `u_is_amo`（含 LR）一律给 6，m2_amo M4/M5（`lr.d/lr.w @+2` → 期望 4）实测
      // 被误报成 6（retired 卡在 L9 之前一直没暴露）。
      // I-216：PMP 拒绝 → access fault（load 5 / store·AMO·SC 7）。
      //   翻译故障优先于 PMP：PA 不可信时不去解释 matcher 的结论。
      //   xtval 口径（I-249）：**R3S1 表 5.2（修订 06）⇒ 5/7 的 mtval = 访问 VA**。
      //   R2S1 的「data access fault 置 0」口径已作废（旧注依据的 sail.json
      //   `base.xtval_nonzero` 不再作为本核依据）；page fault（13/15）与非对齐
      //   （4/6）同样写故障 VA，取指侧 access fault（1）仍写地址。
      // @spec-ref spec/ip/exceptions.md §2.6（R3S1 表 5.2 修订 06 的逐条校验）
      // @spec-ref spec/design/mas_memory.md REQ-MEM-MMU-03 / A-LSU-10（同口径）
      // **故障优先级（as-built，ACT Sv 族）**：`exceptions.md §1.5` —— 参考模型
      //   `config/act/cores/openpif/openpif/openpif.yaml` 的
      //   `MISALIGNED_LDST_EXCEPTION_PRIORITY: low` 规定「非对齐」让位于 page /
      //   access fault，故 **翻译故障（12/13/15、1/5/7）优先于本地故障与
      //   NC-block（4/6）**；PMP 拒绝（5/7）仍排在最后（PA 不可信时不去解释
      //   matcher 的结论）。旧口径是「本地故障优先」（misalign > NC-block > TLB >
      //   PMP），导致 `Sv_Exceptions*_test4_*`（非对齐 + PA 无实现）报 6 而参考
      //   期望 7。本地故障 vs NC-block 之间的相对次序不变。
      // I-206 数据侧：非 canonical VA 是 page fault（13/15），必须在 misalign/
      //   NC-block（4/6）与 PMP（5/7）之前判定；它已并进 `cand_local_fault`
      //   （故本 lane 不发 DTLB 请求），这里只负责给 cause。
      cand[l].exc_cause = canon_fault[l]
                          ? ((u_is_store[l] || (u_is_amo[l] && !u_is_lr[l]))
                             ? EXC_STORE_PAGE_FAULT : EXC_LOAD_PAGE_FAULT)
                        : (tlb_need[l] && tlb_ok[l] && (tlb_fault[l] != MMU_OK))
                          ? exc_cause_e'(tlb_cause[l])
                        : (cand_local_fault[l] ||
                           (cand_nc_blk_f[l] && xlate_pma_hit[l]))
                          ? ((u_is_store[l] || (u_is_amo[l] && !u_is_lr[l]))
                             ? EXC_STORE_MISALIGN : EXC_LOAD_MISALIGN)
                        : (cand_nc_blk_f[l] || cand_pmp_f[l])
                          ? ((u_is_store[l] || (u_is_amo[l] && !u_is_lr[l]))
                             ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS)
                          : exc_cause_e'(tlb_cause[l]);
      // tval 取值（I-249）：access fault（5/7）也取**访问 VA** —— PMP deny 与
      // DTLB 的 `MMU_ACCESS` 都走这一条；本地非对齐 / NC 块越界用 `agu_va`，
      // 页错误用 TLB 给的 tval（同样是 VA）。
      cand[l].exc_tval  = (cand_local_fault[l] || cand_nc_blk_f[l] || cand_pmp_f[l])
                          ? agu_va[l] : tlb_tval[l];
      cand[l].lq_idx    = issue_lq_idx_i[l];
      cand[l].sq_idx    = issue_sq_idx_i[l];
    end
  end

  // =====================================================================
  // I-202：NC 访问的 8 B 块容纳性（**故障**口径，不是旁路口径）
  //   `cand[l].nc` 是 DTLB **翻译后** attr 给出的真实旁路判定，与 M1 消费的
  //   `op_m1[l].nc` 同源（同一份 TLB attr，见 `cand[l].nc = issue_unc_i |
  //   ~tlb_attr[l][5]`）。自然对齐 ⇔ `pa[2:0] + nbytes <= 8`（nbytes ∈ {1,2,4,8}），
  //   所以这条判定与“非对齐”等价：NC 数据只走单拍 8 B beat，非对齐就无法正确
  //   取回 ⇒ 按 ISA 允许的 Device 非对齐 trap 处理（cause 4/6，mtval = VA）。
  //   放在 `cand[l].fault` 里（而不是 `cand_local_fault`）是为了不构成
  //   `fault → tlb_need → tlb_attr → nc → fault` 的组合环。
  // =====================================================================
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      cand_nc_blk_f[l] = cand[l].nc &&
                         (({1'b0, agu_off[l][2:0]} + {1'b0, agu_nbytes[l]}) > 5'd8);
    end
  end

  // =====================================================================
  // I-104：DTLB 翻译前端
  //   lane0 的来源优先级：AMO 读旧值（`amo_q_op.pa` 已是翻译后的 PA，不参与）
  //   > LQ 重放（VA 来自 LQ 表项）> 新发射。lane1 只有新发射。
  //   端口映射/握手/陈旧响应丢弃都在 `openpif_lsu_dtlb_ports` 里（DTLB I-5/I-6）。
  // =====================================================================
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      tlb_lane_v[l]     = 1'b0;
      tlb_need[l]       = 1'b0;
      tlb_lane_va[l]    = '0;
      tlb_lane_store[l] = 1'b0;
      tlb_lane_acc[l]   = MMU_ACC_LOAD;
    end
    // ---- lane0 ----
    if (rpl_cand) begin
      // 重放：本地（对齐/页边界）故障在 I1 重算，这里不省翻译（重放项来自 LQ，
      //   没有本拍 AGU 输入，无法在等待期间重算 misalign）。
      tlb_lane_v[0]     = 1'b1;
      tlb_need[0]       = 1'b1;
      // I-110：成对 load 的第二遍要翻译 **va+8**（相邻两页可以映射到不连续的 PA，
      //   所以不能拿低半的 PA 加 8）。`rpl_pair_hi` 与 `rpl_x4k_hi` 互斥（后者要求
      //   `!is_pair` 的槽命中路径，见 `x4k_hi_of`）。
      tlb_lane_va[0]    = rpl_x4k_hi
                          ? {rpl_op.va[VA_W-1:12] + 1'b1, 12'h000}
                          : (rpl_pair_hi
                             ? (rpl_op.va + VA_W'(lsu_size_bytes(rpl_op.size)))
                             : rpl_op.va);
      tlb_lane_store[0] = 1'b0;              // LQ 只保存 load
      tlb_lane_acc[0]   = MMU_ACC_LOAD;
    end else if (issue_valid_i[0] && !amo_pre) begin
      tlb_lane_v[0]     = 1'b1;
      tlb_need[0]       = !cand_local_fault[0];
      tlb_lane_va[0]    = agu_va[0];
      tlb_lane_store[0] = u_is_store[0];
      tlb_lane_acc[0]   = u_is_rmw[0] ? MMU_ACC_AMO
                                      : (u_is_store[0] ? MMU_ACC_STORE : MMU_ACC_LOAD);
    end
    // ---- lane1 ----
    if (issue_valid_i[1]) begin
      tlb_lane_v[1]     = 1'b1;
      tlb_need[1]       = !cand_local_fault[1];
      tlb_lane_va[1]    = agu_va[1];
      tlb_lane_store[1] = u_is_store[1];
      tlb_lane_acc[1]   = u_is_rmw[1] ? MMU_ACC_AMO
                                      : (u_is_store[1] ? MMU_ACC_STORE : MMU_ACC_LOAD);
    end
  end

  openpif_lsu_dtlb_ports u_dtlb_ports (
      .clk_i             (clk_i),
      .rst_n_i           (rst_n_i),
      .lane_v_i          (tlb_lane_v),
      .lane_va_i         (tlb_lane_va),
      .lane_store_i      (tlb_lane_store),
      .lane_need_i       (tlb_need),
      .lane_acc_i        (tlb_lane_acc),
      .dtlb_req_valid_o  (dtlb_req_valid_o),
      .dtlb_req_ready_i  (dtlb_req_ready_i),
      .dtlb_req_va_o     (dtlb_req_va_o),
      .dtlb_req_acc_o    (dtlb_req_acc_o),
      .dtlb_resp_valid_i (dtlb_resp_valid_i),
      .dtlb_resp_pa_i    (dtlb_resp_pa_i),
      .dtlb_resp_fault_i (dtlb_resp_fault_i),
      .dtlb_resp_cause_i (dtlb_resp_cause_i),
      .dtlb_resp_tval_i  (dtlb_resp_tval_i),
      .dtlb_resp_attr_i  (dtlb_resp_attr_i),
      .xlate_ok_o        (tlb_ok),
      .xlate_pa_o        (tlb_pa),
      .xlate_fault_o     (tlb_fault),
      .xlate_cause_o     (tlb_cause),
      .xlate_tval_o      (tlb_tval),
      .xlate_attr_o      (tlb_attr),
      .store_port_busy_o (tlb_store_busy),
      // RVV S3：向量访存翻译（共享端口 2，见 openpif_lsu_dtlb_ports）
      .vec_v_i           (vec_tlb_v),
      .vec_va_i          (vec_tlb_va),
      .vec_acc_i         (vec_tlb_acc),
      .vec_ok_o          (vec_tlb_ok),
      .vec_pa_o          (vec_tlb_pa),
      .vec_fault_o       (vec_tlb_fault),
      .vec_cause_o       (vec_tlb_cause),
      .vec_tval_o        (vec_tlb_tval),
      .vec_attr_o        (vec_tlb_attr)
  );

  // 翻译后 PA 的 sysmap 命中（每 lane 一份；只喂上面 `cand.exc_cause` 的优先级判定，
  //   不进 fault/NC 判据，因此不构成组合环）。
  openpif_mmu_pma u_pma_t0 (
      .pa_hi_i (tlb_pa[0][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (),
      .hit_o   (xlate_pma_hit[0])
  );
  openpif_mmu_pma u_pma_t1 (
      .pa_hi_i (tlb_pa[1][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (),
      .hit_o   (xlate_pma_hit[1])
  );

