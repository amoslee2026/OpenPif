// =============================================================================
// openpif_lsu_ptw.svh — PTW 只读 probe 口
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：PTW probe 的 L1D 行内直读、miss 走独立 id=2 nc 读通道（不占 MSHR/不填充行）
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §5.1 §15
// @agent-caution probe 不得分配 MSHR/填充 L1D；核心访存永远优先
// =============================================================================
  // =====================================================================
  // PTW 只读 probe 口（memory.md §5.1 / §15 id=2）
  //   命中：L1D 任意状态（含 DIRTY）直接返回行内 64 b —— 脏行即最新值；
  //   miss：以**独立 id=2** 走 `u_ptw_nc` 通道读 L2，等响应后返回 64 b。
  //         不分配 L1D MSHR、不填充 L1D 行，因此与核心 miss/fill 流互不干扰。
  //   **一致性地雷**：PTE 页属可缓存内存（`pma_ptw_mem_i=1`）时，miss 回退**必须**
  //         用 L2 的**可缓存读**（`L2_RD_FILL`），不能走 `L2_OP_NC_LD`：NC 旁路在
  //         L2 里"不碰数据阵列、直接单拍打总线"（`rtl/l2/openpif_l2_nc.sv` 文件头）
  //         ⇒ 若该 PTE 行已被 L1D 逐出并**脏在 L2**（L1D 写回只到 L2、由 L2 决定
  //         何时落内存），NC 读会读**内存里的旧值**，走查看到 `PTE.V=0` ⇒ page
  //         fault。实测（m3_mmu_cov S1，新用例）：M 态建的根表项 `root[2]=0x…0cf`
  //         被 L1D 逐出 → 写回 L2（`l2_wr_*` 上数据正确）→ 首条 S 态取指的 ITLB
  //         走查读 0x8000_4010：L1D `probe_miss` + NC 读回 0 ⇒ cause=12；委派到 S
  //         态后 handler 的取指同样 fault ⇒ 陷阱—重取活锁（instret 冻结在 274）。
  //         旧用例的同一行还驻留 L1D（probe hit），所以基线不复现。
  //         Device/强序页（`pma_ptw_mem_i=0`）保持 NC 旁路：该段的写本来就不进
  //         cache（NC 读即最新值），且 B 档的 `pma_ptw_deny` 走 cause 5 口径。
  //         退场条件：`PTW_PMA_CHECK=1`（PtwCachePath B 档，probe 改走 L1D MSHR +
  //         id=0 RD_FILL）落 main 后，删除本处的 op 覆盖与 8 B 切片即可。
  //   握手：`ptw_probe_req_ready_o` 只在**真的接受**（L1D 拿到 tag 口）时为 1，
  //         且一次 probe 在途期间不再接受第二笔（每拍至多 1 次、不丢弃、可被等待）。
  //   顺序：L1D 命中读到的行内容已含所有**已退休**store（屏障/`sfence` 语义要求
  //         PTW 只在 LSU 排空后使用；SQ 里更年轻的 store 不参与）。
  //   I-216：PTE 读也要过 PMP（S 特权、只需 R）。被拒时**不访问存储**，受理后
  //         一拍直接回一条 err 响应 ⇒ PTW 走 `mem_rsp_err` 路径报 access fault
  //         （`translationException(Load(PageTableEntry), PTW_No_Access)`）。
  // =====================================================================
  logic ptw_deny_hs, ptw_deny_d_q;
  assign ptw_deny_hs = ptw_probe_req_valid_i && !ptw_busy_q && pmp_ptw_deny_i;
  assign ptw_l1d_v = ptw_probe_req_valid_i && !ptw_busy_q && !pmp_ptw_deny_i;
  assign ptw_probe_req_ready_o = (ptw_l1d_r || pmp_ptw_deny_i) && !ptw_busy_q;
  assign ptw_probe_rsp_valid_o = ptw_rsp_v_q;
  assign ptw_probe_rsp_data_o  = ptw_rsp_data_q;
  assign ptw_probe_rsp_err_o   = ptw_rsp_err_q;

  assign ptw_nc_v = ptw_nc_go_q;

  // 本次 probe 的回退路由（在受理拍锁存，单笔在途期间不变）：1 = L2 可缓存读。
  logic ptw_cacheable_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) ptw_cacheable_q <= 1'b0;
    else if (ptw_l1d_v && ptw_l1d_r) ptw_cacheable_q <= pma_ptw_mem_i;
  end

  // 专用 L2 读通道（id=2）：nbytes=8 / uns；本模块把它当"一笔读"用，实际 L2 操作码
  //   在 `l2_req_type_o` 处按 `ptw_cacheable_q` 分流（可缓存页 `RD_FILL` /
  //   Device 页沿用本模块给出的 `NC_LD`，见上面的"一致性地雷"）。
  openpif_lsu_nc_path #(.NC_ID(4'h2)) u_ptw_nc (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n_i),
      .req_valid_i    (ptw_nc_v),
      .req_ready_o    (ptw_nc_r),
      .req_is_store_i (1'b0),
      .req_pa_i       (ptw_pa_q),
      .req_off_i      ({1'b0, ptw_pa_q[2:0]}),
      .req_nbytes_i   (4'd8),
      .req_uns_i      (1'b1),
      .req_is_fp_i    (1'b0),
      .req_wdata_i    (64'd0),
      .req_tag_i      (ROB_W'(0)),
      .req_idx_i      (7'd0),
      // I-170/I-171：PTW 的 probe 只用普通 NC 读，无原子/独占语义
      .req_is_atomic_i(1'b0),
      .req_is_sc_i    (1'b0),
      .req_amo_op_i   (AMO_NONE),
      .req_size_i     (2'd0),
      .req_excl_i     (1'b0),
      .l2_req_valid_o (ptw_nc_l2_v),
      .l2_req_ready_i (ptw_l2_req_r),
      .l2_req_type_o  (ptw_nc_l2_type),
      .l2_req_pa_o    (ptw_nc_l2_pa),
      .l2_req_id_o    (ptw_nc_l2_id),
      .l2_req_lock_o  (),
      .l2_nc_wdata_o  (ptw_nc_wdata_dum),
      .l2_nc_wstrb_o  (ptw_nc_wstrb_dum),
      .l2_rsp_valid_i (ptw_nc_l2_rsp_v),
      .l2_rsp_id_i    (l2_rsp_id_i),
      // 可缓存读（`L2_RD_FILL`）回的是**整条 64 B 行**（与 L1D refill 同形态）⇒ 按
      // probe 的 pa[5:3] 取本次的 8 B 块，`u_ptw_nc` 再按 pa[2:0] 取字节；NC 读
      // 仍回"该 8 B 块"在低位（原契约）。PTE 恒 8 B 对齐，不跨 64 B 行。
      .l2_rsp_data_i  (ptw_cacheable_q
                       ? l2_rsp_data_i[{ptw_pa_q[5:3], 6'b0} +: 64]
                       : l2_rsp_data_i[63:0]),
      .l2_rsp_err_i   (l2_rsp_err_i),
      .l2_rsp_excl_i  (1'b0),
      .done_valid_o   (ptw_nc_done),
      .done_is_store_o(ptw_nc_is_store_dum),
      .done_is_fp_o   (ptw_nc_is_fp_dum),
      .done_idx_o     (ptw_nc_idx_dum),
      .done_tag_o     (ptw_nc_tag_dum),
      .done_data_o    (ptw_nc_data),
      .done_err_o     (ptw_nc_err),
      .done_is_atomic_o(),
      .done_is_sc_o   (),
      .done_new_o     (),
      .done_excl_o    (),
      .busy_o         (ptw_nc_busy_dum)
  );

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ptw_busy_q   <= 1'b0;
      ptw_nc_go_q  <= 1'b0;
      ptw_pa_q     <= '0;
      ptw_rsp_v_q  <= 1'b0;
      ptw_rsp_data_q <= '0;
      ptw_rsp_err_q  <= 1'b0;
      ptw_deny_d_q   <= 1'b0;
    end else begin
      // 受理：L1D 给了 tag 口（命中/miss 结果在 2~3 拍后由 L1D 给出）
      if (ptw_l1d_v && ptw_l1d_r) begin
        ptw_busy_q <= 1'b1;
        ptw_pa_q   <= ptw_probe_req_addr_i;
      end

      // I-216：PMP 拒绝 ⇒ 不碰存储，受理后一拍回 err（单拍脉冲，与命中同形态）
      ptw_deny_d_q <= ptw_deny_hs;
      if (ptw_deny_hs) ptw_busy_q <= 1'b1;
      if (ptw_deny_d_q) ptw_busy_q <= 1'b0;

      // L1D miss -> 待发独立 id 的 L2 NC 读（probe 通道被 L2 接收后清标志）
      if (ptw_l1d_miss) ptw_nc_go_q <= 1'b1;
      if (ptw_nc_v && ptw_nc_r) ptw_nc_go_q <= 1'b0;

      // 响应：命中（行内直接读）或 miss（L2 往返）各一条，寄存成单拍脉冲
      ptw_rsp_v_q <= ptw_l1d_hit | ptw_nc_done | ptw_deny_d_q;
      if (ptw_l1d_hit) begin
        ptw_rsp_data_q <= ptw_l1d_data;
        ptw_rsp_err_q  <= ptw_l1d_err;
      end else if (ptw_nc_done) begin
        ptw_rsp_data_q <= ptw_nc_data;
        ptw_rsp_err_q  <= ptw_nc_err;
      end else if (ptw_deny_d_q) begin
        ptw_rsp_data_q <= 64'd0;
        ptw_rsp_err_q  <= 1'b1;
      end
      if (ptw_l1d_hit || ptw_nc_done) ptw_busy_q <= 1'b0;
    end
  end

