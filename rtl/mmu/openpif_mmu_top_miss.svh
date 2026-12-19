// openpif_mmu_top_miss.svh — openpif_mmu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：uTLB 缺失/L2 查找/引擎请求、走查完成与 uTLB 填充、PMA 合成、故障汇聚
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/memory.md §12（MMU 组织、延时、A/D）、§13（PMA/PMP）
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。
  // =========================================================================
  // uTLB 侧连线
  // =========================================================================
  logic             itlb_miss_valid, itlb_miss_ready, itlb_busy, itlb_evt_miss;
  logic [VA_W-1:0]  itlb_miss_va;
  logic             itlb_fill_valid;
  mmu_entry_t       itlb_fill_entry;
  logic             itlb_fault_valid;
  logic [1:0]       itlb_fault_kind;
  logic [4:0]       itlb_fault_cause;

  logic                   dtlb_miss_valid;
  logic                   dtlb_miss_ready;
  logic [VA_W-1:0]        dtlb_miss_va;
  logic [1:0]             dtlb_miss_acc;
  logic [1:0]             dtlb_miss_lane;
  logic                   dtlb_busy, dtlb_evt_miss;
  logic                   dtlb_fill_valid;
  logic [1:0]             dtlb_fill_lane;
  mmu_entry_t             dtlb_fill_entry;
  logic                   dtlb_fault_valid;
  logic [1:0]             dtlb_fault_lane;
  logic [1:0]             dtlb_fault_kind;
  logic [4:0]             dtlb_fault_cause;

  // uTLB 的 miss 在引擎处汇总：DTLB 优先（memory.md §12 的仲裁口径）。

  // =========================================================================
  // 有效特权（MPRV 只作用于 load/store）
  // =========================================================================
  logic [1:0] eff_priv;
  assign eff_priv = i_mstatus_mprv ? i_mstatus_mpp : i_priv;

  // =========================================================================
  // 失效队列 + 序列
  // =========================================================================
  logic             inv_cmd_valid;
  logic [VA_W-13:0] inv_cmd_va;
  logic [15:0]      inv_cmd_asid;
  // 第二份失效键（纯扇出复制，tlb_inval 同拍同值）：A→itlb/l2tlb，B→dtlb。
  // 见 openpif_tlb_inval 里 out_va_b_q 的注释（单寄存器扇出 80 项时 clk-Q 就 0.195）。
  logic [VA_W-13:0] inv_cmd_va_b;
  logic [15:0]      inv_cmd_asid_b;
  logic             inv_cmd_all_va, inv_cmd_all_asid;
  logic             inv_pop;
  logic             inv_busy, inv_done, inv_push_ready;
  logic             force_accept;      // skid 受理 satp 全清命令的脉冲

  logic             satp_pend_q;
  logic             satp_run_q;       // 本轮失效序列由 satp 写发起（优先的全表失效）
  logic             satp_flush_now;
  assign satp_flush_now = i_satp_wr;
  // I-330/I-325 护栏 1：sysmap 段 CSR 重写 → **1 拍 uTLB 专用清除**。attr 只缓存在
  // uTLB 项里（L2 行 80 bit 无 sysmap 派生态）⇒ 不进失效队列、不扫 L2、不拉
  // i_stall。打一拍（sysmap_flush_q）保证清除发生在 sysmap 寄存器出新值的下一拍：
  // W 拍在途的填充项用的是旧表值，W+1 拍被清掉不残留。在飞 str 慢路径**不杀**，
  // 让它照常给完响应（杀掉 = 丢响应 = 请求方悬挂）。
  logic             sysmap_flush_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) sysmap_flush_q <= 1'b0;
    else          sysmap_flush_q <= i_sysmap_wr;
  end

  logic             flush_pending;
  logic             inval_issue;
  logic             inval_fire;
  logic             inv_complete;
  logic             drain_ok;
  typedef enum logic [1:0] {
    INV_IDLE  = 2'd0,
    INV_WAIT  = 2'd1
  } inv_state_e;
  inv_state_e       inv_state_q;

  logic             cmd_valid;
  logic [VA_W-13:0] cmd_va;
  logic [15:0]      cmd_asid;
  logic [VA_W-13:0] cmd_va_b;
  logic [15:0]      cmd_asid_b;
  logic             cmd_all_va, cmd_all_asid;
  logic             l2_inval_busy, l2_inval_ready;
  logic             sfence_push_ok;

  // TS-47 微刀：satp 全清命令经 force_load 直入 skid 寄存（优先保持：仅 skid
  // 空闲时插队），命令 mux 整段删除——uTLB 失效比较键 = skid 寄存器直出。
  assign cmd_valid    = inv_cmd_valid;
  assign cmd_va       = inv_cmd_va;
  assign cmd_asid     = inv_cmd_asid;
  assign cmd_va_b     = inv_cmd_va_b;
  assign cmd_asid_b   = inv_cmd_asid_b;
  assign cmd_all_va   = inv_cmd_all_va;
  assign cmd_all_asid = inv_cmd_all_asid;
  // 一轮序列完成：L2 扫描排空。只有「本轮执行的是队列头命令」才弹出队列——
  // satp 全表失效优先执行，队列头留到下一轮，不能在这一轮被误弹。
  assign inv_complete = (inv_state_q == INV_WAIT) && !l2_inval_busy;
  // 微刀：pop 无条件（完成即释放 skid）；「force 轮不弹队列头」由队列内的
  // out_is_force_q 门控（do_pop），satp_run_q 只剩 done 脉冲职责。
  assign inv_pop      = inv_complete;

  assign flush_pending = inv_busy || satp_pend_q || (inv_state_q != INV_IDLE) ||
                         sfence_valid_i || satp_flush_now;
  assign sfence_busy_o = flush_pending;

  // I-250：sfence.vma 入队前等 SQ 排空 -------------------------------------------------
  //   只在 i_sq_quiet（= LSU `sq_bar_ok`）时把 sfence 交给失效队列，`ready` 同步门控
  //   ⇒ flush_ctrl 的 `sf_pend_q` 会一直保持到排空完成才前进（一次 sfence 只入队一次）。
  //   为什么是 sq_bar_ok 而不是 LSU 的整条 fence 屏障（`bar_done_base`）：后者额外要求
  //   `!l1d_mshr_full`，而 L1D 的 MSHR 在长 miss 序列里可以长期为满 ⇒ 会把 sfence 变成
  //   新的挂点；sfence 的 ISA 要求只是「之前的 store 对走查可见」，即离开 SQ 落进 L1D。
  //   排空期间 flush_pending=1 会挡住新的翻译请求，但 SQ 的写回不需要翻译，不会自锁。
  assign sfence_push_ok = sfence_valid_i && i_sq_quiet;
  assign sfence_ready_o = inv_push_ready && i_sq_quiet;

  // =========================================================================
  // 翻译引擎
  // =========================================================================
  typedef enum logic [2:0] {
    ENG_IDLE    = 3'd0,
    ENG_L2      = 3'd1,
    ENG_PTW_REQ = 3'd2,
    ENG_PTW     = 3'd3,
    ENG_L2FILL  = 3'd4
  } eng_state_e;

  eng_state_e       eng_state_q;
  logic [1:0]       eng_tgt_q;
  logic [1:0]       eng_lane_q;
  logic [1:0]       eng_acc_q;
  logic [VA_W-1:0]  eng_va_q;
  mmu_entry_t       fill_entry_q;

  logic             l2_lookup_valid, l2_lookup_ready;
  logic [VA_W-1:0]  l2_lookup_va;
  logic [1:0]       l2_lookup_tgt, l2_lookup_lane;
  logic             l2_resp_valid, l2_resp_hit;
  logic [1:0]       l2_resp_tgt, l2_resp_lane;
  mmu_entry_t       l2_resp_entry;
  logic             l2_fill_valid, l2_fill_ready;
  logic             l2_evt_miss, l2_parity_err;

  logic             sel_dtlb_miss;
  logic             sel_itlb_miss;
  logic             l2_take;

  assign sel_dtlb_miss = dtlb_miss_valid;
  assign sel_itlb_miss = !dtlb_miss_valid && itlb_miss_valid;
  assign l2_lookup_valid = (eng_state_q == ENG_IDLE) && (sel_dtlb_miss || sel_itlb_miss);
  assign l2_lookup_va    = sel_dtlb_miss ? dtlb_miss_va : itlb_miss_va;
  assign l2_lookup_tgt   = sel_dtlb_miss ? 2'd0 : 2'd1;
  assign l2_lookup_lane  = sel_dtlb_miss ? dtlb_miss_lane : 2'd0;
  assign l2_take         = l2_lookup_valid && l2_lookup_ready;

  assign dtlb_miss_ready = l2_take && sel_dtlb_miss;
  assign itlb_miss_ready = l2_take && sel_itlb_miss;

  assign evt_itlb_miss_o = itlb_evt_miss;
  assign evt_dtlb_miss_o = dtlb_evt_miss;
  assign evt_l2tlb_miss_o = l2_evt_miss;

  // ---- 走查器（0=DTLB，1=ITLB）--------------------------------------------
  logic             dw_req_valid, dw_req_ready;
  logic             dw_done_valid, dw_done_ready;
  mmu_entry_t       dw_done_entry;
  logic             dw_fault_valid;
  logic [1:0]       dw_fault_kind;
  logic [4:0]       dw_fault_cause;
  logic             dw_mem_valid, dw_mem_ready, dw_mem_amo;
  logic [PA_W-1:0]  dw_mem_pa;
  logic [63:0]      dw_mem_wdata;
  logic             dw_mem_rsp_valid;
  logic             dw_busy;

  logic             iw_req_valid, iw_req_ready;
  logic             iw_done_valid, iw_done_ready;
  mmu_entry_t       iw_done_entry;
  logic             iw_fault_valid;
  logic [1:0]       iw_fault_kind;
  logic [4:0]       iw_fault_cause;
  logic             iw_mem_valid, iw_mem_ready, iw_mem_amo;
  logic [PA_W-1:0]  iw_mem_pa;
  logic [63:0]      iw_mem_wdata;
  logic             iw_mem_rsp_valid;
  logic             iw_busy;

  assign dw_req_valid = (eng_state_q == ENG_PTW_REQ) && (eng_tgt_q == 2'd0);
  assign iw_req_valid = (eng_state_q == ENG_PTW_REQ) && (eng_tgt_q == 2'd1);
  assign dw_done_ready = (eng_state_q == ENG_PTW) && (eng_tgt_q == 2'd0);
  assign iw_done_ready = (eng_state_q == ENG_PTW) && (eng_tgt_q == 2'd1);

  // ---- uTLB 填充（L2 命中拍 / 走查完成拍）--------------------------------
  logic             l2_hit_fill;
  logic             walk_fill;
  // 走查受理拍（done 有效）：fill_entry_aug 在此拍锁入 fill_entry_q（A-230）
  logic             walk_done;
  logic [1:0]       fill_tgt;
  logic [1:0]       fill_lane;
  mmu_entry_t       fill_entry;

  assign l2_hit_fill  = (eng_state_q == ENG_L2) && l2_resp_valid && l2_resp_hit;
  assign walk_done    = (eng_state_q == ENG_PTW) &&
                        ((eng_tgt_q == 2'd0) ? dw_done_valid : iw_done_valid);
  assign walk_fill    = (eng_state_q == ENG_L2FILL) && l2_fill_ready;
  assign fill_tgt     = walk_fill ? eng_tgt_q : l2_resp_tgt;
  assign fill_lane    = walk_fill ? eng_lane_q : l2_resp_lane;
  // A-230/X-02：fill 时按**页基址**做一次 sysmap PMA 查表，6 bit 段属性随项缓存
  // （命中拍不再做 8 段 PMA 比较，io_out 0.51→≤0.35）。跨段超级页统一取基址段
  // 属性（A-230，期望行为）。两个填充源：
  //   a) 走查轮：done_entry（walker 寄存）→ ppn（=页基址 pa_hi）→ PMA →
  //      **fill_entry_q 专用寄存器**（Main 复盘指令：阵列写端口不直连单拍组合源）；
  //   b) L2 命中轮：l2_resp_entry（L2 行寄存 s2_raw_q/s2_size_q）→ ppn → PMA →
  //      同拍回填+响应（+1 拍会破坏 i10 逐位 1,666,740，故保持基寄存器+单拍 Cone；
  //      tb_mmu_top ⑧ 提供远隔拍属性持久性证据）。
  // `ppn` 已按页对齐（走查期检查）⇒ 页基址 pa_hi = ppn 本身。
  mmu_entry_t              fill_src_entry;
  logic [PA_W-13:0]        fill_pa_hi;
  pma_attr_t               fill_pma;
  logic [5:0]              fill_pma6;
  mmu_entry_t              fill_entry_aug;

  assign fill_src_entry = (eng_tgt_q == 2'd0) ? dw_done_entry : iw_done_entry;
  // 页基址 = 各自源项的 ppn：走查轮取 done_entry.ppn（walk_done 拍，随
  // fill_entry_aug 锁入专用寄存器）；L2 轮取 l2_resp_entry.ppn（ENG_L2 回填拍）。
  assign fill_pa_hi = walk_done ? fill_src_entry.ppn[PA_W-13:0]
                                : l2_resp_entry.ppn[PA_W-13:0];

  openpif_mmu_pma u_pma_fill (
      .pa_hi_i (fill_pa_hi),
      .base_i  (i_sysmap_base),
      .mask_i  (i_sysmap_mask),
      .attr_i  (i_sysmap_attr),
      .attr_o  (fill_pma)
  );

  assign fill_pma6 = mmu_pma6_pack(fill_pma);

  always_comb begin
    fill_entry_aug         = fill_src_entry;
    fill_entry_aug.pma     = fill_pma6;
  end

  mmu_entry_t         l2_fill_entry;
  always_comb begin
    l2_fill_entry          = l2_resp_entry;
    l2_fill_entry.pma      = fill_pma6;
  end

  assign fill_entry   = walk_fill ? fill_entry_q : l2_fill_entry;

  assign itlb_fill_valid  = (l2_hit_fill || walk_fill) && (fill_tgt == 2'd1);
  assign dtlb_fill_valid  = (l2_hit_fill || walk_fill) && (fill_tgt == 2'd0);
  assign itlb_fill_entry  = fill_entry;
  assign dtlb_fill_entry  = fill_entry;
  assign dtlb_fill_lane   = fill_lane;

  // ---- 走查失败 -----------------------------------------------------------
  assign dtlb_fault_valid = dw_fault_valid && (eng_tgt_q == 2'd0) &&
                            (eng_state_q == ENG_PTW);
  assign dtlb_fault_lane  = eng_lane_q;
  assign dtlb_fault_kind  = dw_fault_kind;
  assign dtlb_fault_cause = dw_fault_cause;
  assign itlb_fault_valid = iw_fault_valid && (eng_tgt_q == 2'd1) &&
                            (eng_state_q == ENG_PTW);
  assign itlb_fault_kind  = iw_fault_kind;
  assign itlb_fault_cause = iw_fault_cause;

  // ---- L2 填充 ------------------------------------------------------------
  assign l2_fill_valid = (eng_state_q == ENG_L2FILL);

