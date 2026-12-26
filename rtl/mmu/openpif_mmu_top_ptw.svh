// openpif_mmu_top_ptw.svh — openpif_mmu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：PTE 访存口仲裁与 PMA 检查、失效/扫描例化与 ITLB/DTLB/L2TLB/PTW 例化
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/memory.md §12（MMU 组织、延时、A/D）、§13（PMA/PMP）
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。
  // =========================================================================
  // PTE 访存口仲裁（DTLB walker 优先，1 笔在途）
  // =========================================================================
  logic             mem_outstanding_q;
  logic             mem_owner_q;
  logic             mem_grant0, mem_grant1;
  logic             ptw_req_fire;

  assign mem_grant0 = !mem_outstanding_q && dw_mem_valid;
  assign mem_grant1 = !mem_outstanding_q && !dw_mem_valid && iw_mem_valid;
  assign dw_mem_ready = mem_grant0 && ptw_req_ready_i;
  assign iw_mem_ready = mem_grant1 && ptw_req_ready_i;

  assign ptw_req_valid_o = mem_grant0 || mem_grant1;
  assign ptw_req_pa_o    = mem_grant0 ? dw_mem_pa : iw_mem_pa;
  assign ptw_req_amo_o   = mem_grant0 ? dw_mem_amo : iw_mem_amo;
  assign ptw_req_wdata_o = mem_grant0 ? dw_mem_wdata : iw_mem_wdata;
  assign ptw_req_fire    = ptw_req_valid_o && ptw_req_ready_i;

  assign dw_mem_rsp_valid = ptw_rsp_valid_i && (mem_owner_q == 1'b0);
  assign iw_mem_rsp_valid = ptw_rsp_valid_i && (mem_owner_q == 1'b1);

  assign evt_ptw_busy_o = dw_busy | iw_busy;

  // =========================================================================
  // PTE 访存必须落在**内存**段（手册 M-M-12 / §6.1.3）
  //   走查读 PTE 或写回 A/D 位时，若该 PA 的 PMA 段不是 cacheable 内存
  //   （Device / IO / 无命中默认 Device），必须报 **access fault**
  //   （取指 1 / load 5 / store·AMO 7）——而不是把总线返回的 0 当 PTE ⇒ page fault 13/15。
  //   窄方案（不动 dtlb/itlb/mmu_pkg）：只在 PTW 响应拍把该笔访存标成总线错误，
  //   由 `openpif_ptw` 既有的 `mem_rsp_err_i → MMU_ACCESS → cause 5/7/1` 链路收口。
  //   判定用 4 KB 页基址（段粒度 ≥ 4 KB，sysmap 的 mask 保证基址落在同一段）。
  // =========================================================================
  logic [PA_W-1:0] ptw_mem_pa;
  pma_attr_t       ptw_mem_pma;
  logic            ptw_pma_nonmem, ptw_rsp_err_eff;

  assign ptw_mem_pa = mem_owner_q ? iw_mem_pa : dw_mem_pa;

  logic            ptw_mem_hit;

  openpif_mmu_pma u_pma_ptw (
      .pa_hi_i (ptw_mem_pa[PA_W-1:12]),
      .base_i  (i_sysmap_base),
      .mask_i  (i_sysmap_mask),
      .attr_i  (i_sysmap_attr),
      .attr_o  (ptw_mem_pma),
      .hit_o   (ptw_mem_hit)
  );

  // 判据（M-V3，`spec/ip/memory_model.md:417`）：**SO=1 的区域不能存放页表** ——
  //   手册 §6.1.1「Device 段不能存放指令和页表」；`so` 是「强序/Device」属性，
  //   而 `c=0` 只表示「不可缓存」（BOOTROM 的 ATTR_NC 就是 c=0/so=0，仍是内存）。
  //   历史坑（I-553 / PTW-PMA-DEFAULT-HIT）：曾用 `~c`，把官方 smoke_bus（镜像
  //   链接在 PA 0x0、页表落在 BOOTROM/ATTR_NC 段）的每一次 PTE 读判成 access
  //   fault ⇒ `crt0 __fail` @11,569 拍。
  //   最终判据 = **明确命中**的 SO=1 段（`hit && so`）：未配置 sysmap 的环境
  //   （参考 TB 全量例把镜像链在低地址、页表落在段外）不得被默认 Device 误伤；
  //   而用例显式声明 SO=1 段时（`m3_fault` 的 0x0100_0000 Device 段、
  //   `m3_mmu_cov2` 的段 6）仍必须报 access fault。
  assign ptw_pma_nonmem  = ptw_mem_hit && ptw_mem_pma.so;

  assign ptw_rsp_err_eff = ptw_rsp_err_i || ptw_pma_nonmem;

  // =========================================================================
  // 排空判定与失效执行
  // =========================================================================
  // TS-40：`drain_ok` 一拍寄存后再用。flat 实测最差 reg2reg 路径是
  //   `u_dtlb/pend_valid_q[*] → busy_o → drain_ok → inval_issue → l2tlb.clr_idx_q`
  // ——跨越 uTLB 的 pending 位、顶层排空与（4 项相与）、失效队列到 L2 TLB 的
  // 扫描状态机，单拍 40+ 级。`drain_ok` 一旦为 1，`flush_pending` 必然为 1
  // （命令在队列里或在路上）⇒ 所有 TLB 都被 `i_stall` 挡住，不可能有新查找被受理、
  // 也不可能有新的在途项 ⇒ 延迟一拍使用它不会漏判（排空是单调的）。
  // 代价：sfence.vma/satp 的全表失效晚 1 拍开始。
  logic drain_ok_q;
  assign drain_ok = (eng_state_q == ENG_IDLE) && !itlb_busy && !dtlb_busy &&
                    !dw_busy && !iw_busy;
  assign inval_issue = (inv_state_q == INV_IDLE) && cmd_valid && drain_ok_q;
  assign inval_fire  = inval_issue && l2_inval_ready;

  // =========================================================================
  // 顶层输出
  // =========================================================================
  assign tlb_busy_o = flush_pending || (eng_state_q != ENG_IDLE) ||
                      dw_busy || iw_busy;
  assign parity_err_o = l2_parity_err;
  // satp 全表失效在自己那一轮完成时给 done 脉冲；扫描期间又来的 satp 写
  // （satp_pend_q 仍为 1）留到下一轮，这里不提前宣告完成。
  assign sfence_done_o = inv_done || (inv_complete && satp_run_q && !satp_pend_q);

  // =========================================================================
  // 实例化：失效队列
  // =========================================================================
  openpif_tlb_inval u_inval (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .push_valid_i  (sfence_push_ok),
      .push_ready_o  (inv_push_ready),
      .push_va_i     (sfence_va_i),
      .push_asid_i   (sfence_asid_i),
      .cmd_valid_o   (inv_cmd_valid),
      .cmd_va_o      (inv_cmd_va),
      .cmd_asid_o    (inv_cmd_asid),
      .cmd_va_b_o    (inv_cmd_va_b),
      .cmd_asid_b_o  (inv_cmd_asid_b),
      .cmd_all_va_o  (inv_cmd_all_va),
      .cmd_all_asid_o(inv_cmd_all_asid),
      .force_load_i  (satp_pend_q),
      .force_accept_o(force_accept),
      .pop_i         (inv_pop),
      .busy_o        (inv_busy),
      .done_o        (inv_done)
  );

  // =========================================================================
  // 实例化：ITLB
  // =========================================================================
  openpif_itlb u_itlb (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n_i),
      .req_valid_i     (itlb_req_valid_i),
      .req_va_i        (itlb_req_va_i),
      .req_ready_o     (itlb_req_ready_o),
      .resp_valid_o    (itlb_resp_valid_o),
      .resp_ppn_o      (itlb_resp_ppn_o),
      .resp_perm_o     (itlb_resp_perm_o),
      .resp_fault_o    (itlb_resp_fault_o),
      .resp_attr_o     (itlb_resp_attr_o),
      .resp_cause_o    (itlb_resp_cause_o),
      .i_satp_mode     (i_satp_mode),
      .i_satp_asid     (i_satp_asid),
      .i_priv          (i_priv),
      .i_mstatus_sum   (i_mstatus_sum),
      .i_mstatus_mxr   (i_mstatus_mxr),
      .i_pmp_perm      (i_pmp_perm),
      .i_sysmap_base   (i_sysmap_base),
      .i_sysmap_mask   (i_sysmap_mask),
      .i_sysmap_attr   (i_sysmap_attr),
      .miss_valid_o    (itlb_miss_valid),
      .miss_ready_i    (itlb_miss_ready),
      .miss_va_o       (itlb_miss_va),
      .fill_valid_i    (itlb_fill_valid),
      .fill_entry_i    (itlb_fill_entry),
      .fault_valid_i   (itlb_fault_valid),
      .fault_kind_i    (itlb_fault_kind),
      .fault_cause_i   (itlb_fault_cause),
      .i_sysmap_flush_i(sysmap_flush_q),
      .inval_valid_i   (inval_issue),
      .inval_va_i      (cmd_va_b),
      .inval_asid_i    (cmd_asid_b),
      .inval_all_va_i  (cmd_all_va),
      .inval_all_asid_i(cmd_all_asid),
      .i_stall_i       (flush_pending),
      .busy_o          (itlb_busy),
      .evt_miss_o      (itlb_evt_miss)
  );

  // =========================================================================
  // 实例化：DTLB
  // =========================================================================
  openpif_dtlb u_dtlb (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n_i),
      .req_valid_i     (dtlb_req_valid_i),
      .req_ready_o     (dtlb_req_ready_o),
      .req_va_i        (dtlb_req_va_i),
      .req_acc_i       (dtlb_req_acc_i),
      .resp_valid_o    (dtlb_resp_valid_o),
      .resp_pa_o       (dtlb_resp_pa_o),
      .resp_perm_o     (dtlb_resp_perm_o),
      .resp_fault_o    (dtlb_resp_fault_o),
      .resp_cause_o    (dtlb_resp_cause_o),
      .resp_tval_o     (dtlb_resp_tval_o),
      .resp_attr_o     (dtlb_resp_attr_o),
      .i_satp_mode     (i_satp_mode),
      .i_satp_asid     (i_satp_asid),
      .i_priv          (eff_priv),
      .i_mstatus_sum   (i_mstatus_sum),
      .i_mstatus_mxr   (i_mstatus_mxr),
      .i_pmp_perm      (i_pmp_perm),
      .i_sysmap_base   (i_sysmap_base),
      .i_sysmap_mask   (i_sysmap_mask),
      .i_sysmap_attr   (i_sysmap_attr),
      .miss_valid_o    (dtlb_miss_valid),
      .miss_ready_i    (dtlb_miss_ready),
      .miss_va_o       (dtlb_miss_va),
      .miss_acc_o      (dtlb_miss_acc),
      .miss_lane_o     (dtlb_miss_lane),
      .fill_valid_i    (dtlb_fill_valid),
      .fill_lane_i     (dtlb_fill_lane),
      .fill_entry_i    (dtlb_fill_entry),
      .fault_valid_i   (dtlb_fault_valid),
      .fault_lane_i    (dtlb_fault_lane),
      .fault_kind_i    (dtlb_fault_kind),
      .fault_cause_i   (dtlb_fault_cause),
      .i_sysmap_flush_i(sysmap_flush_q),
      .inval_valid_i   (inval_issue),
      .inval_va_i      (cmd_va_b),
      .inval_asid_i    (cmd_asid_b),
      .inval_all_va_i  (cmd_all_va),
      .inval_all_asid_i(cmd_all_asid),
      .i_stall_i       (flush_pending),
      .busy_o          (dtlb_busy),
      .evt_miss_o      (dtlb_evt_miss)
  );

  // =========================================================================
  // 注意：**不对「PA 不落任何 sysmap 段」报 access fault**（实测冲突，2026-11-26）
  //   参考模型 `models/model_v2/mem` 把 `[0x8000_0000,0xC000_0000)` 之外当总线错误 ⇒
  //   access fault（ACT `RVMODEL_ACCESS_FAULT_ADDRESS*=0x2000_0000` 族因此期望
  //   5/7）；但参考 TB 全量例的 TB（`verification/tb/vendor/vendor_axi_ram.sv:19-27`）在**低区**
  //   模拟了厂商地址图的多个窗口（printf `0x01ff_fff0`、APB 定时器 `0x1001_1000`、
  //   PLIC `0x0b00_0000`、CLINT `0x0b40_0000`、DDR 后备 `0x0100_0000`、
  //   NC 别名 `0xa000_0000`、哑区 `0x0800_0000`），这些 PA 都不落本核 8 段
  //   ⇒ 一旦按「无段即 fault」判，12 个官方用例在首次 print/store 就报 cause 7
  //   （实测 `hello_world` fault_pc=0x800018de `sw a5,-16(a4)` → `0x01ff_fff0`）。
  //   8 段装不下 7 个厂商窗口，且 crt0_hp.s 只重配段 4（低 1 MiB MEM）⇒ 两者不可
  //   同时满足。**参考 TB 19/0/0 是签核硬门**，故保持 sysmap「无命中 = Device 默认、
  //   可读写」的既有口径；ACT 该 6 例按 known-conflict 记录（ / I-254）。
  // =========================================================================

  // =========================================================================
  // 实例化：L2 TLB
  // =========================================================================
  openpif_l2tlb u_l2tlb (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .lookup_valid_i(l2_lookup_valid),
      .lookup_ready_o(l2_lookup_ready),
      .lookup_va_i   (l2_lookup_va[VA_W-1:12]),
      .lookup_asid_i (i_satp_asid),
      .lookup_tgt_i  (l2_lookup_tgt),
      .lookup_lane_i (l2_lookup_lane),
      .resp_valid_o  (l2_resp_valid),
      .resp_hit_o    (l2_resp_hit),
      .resp_tgt_o    (l2_resp_tgt),
      .resp_lane_o   (l2_resp_lane),
      .resp_entry_o  (l2_resp_entry),
      .fill_valid_i  (l2_fill_valid),
      .fill_ready_o  (l2_fill_ready),
      .fill_entry_i  (fill_entry_q),
      .inval_valid_i (inval_issue),
      .inval_ready_o (l2_inval_ready),
      .inval_va_i    (cmd_va),
      .inval_asid_i  (cmd_asid),
      .inval_all_va_i(cmd_all_va),
      .inval_all_asid_i(cmd_all_asid),
      .inval_busy_o  (l2_inval_busy),
      .i_stall_i     (1'b0),
      .evt_miss_o    (l2_evt_miss),
      .parity_err_o  (l2_parity_err)
  );

  // =========================================================================
  // 实例化：2 × PTW
  // =========================================================================
  openpif_ptw u_ptw_d (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .req_valid_i        (dw_req_valid),
      .req_ready_o        (dw_req_ready),
      .req_va_i           (eng_va_q),
      .req_acc_i          (eng_acc_q),
      .i_satp_mode        (i_satp_mode),
      .i_satp_asid        (i_satp_asid),
      .i_satp_ppn         (i_satp_ppn),
      .i_menvcfg_adue     (i_menvcfg_adue),
      .i_menvcfg_pbmte    (i_menvcfg_pbmte),
      .done_valid_o       (dw_done_valid),
      .done_ready_i       (dw_done_ready),
      .done_entry_o       (dw_done_entry),
      .fault_valid_o      (dw_fault_valid),
      .fault_kind_o       (dw_fault_kind),
      .fault_cause_o      (dw_fault_cause),
      .mem_req_valid_o    (dw_mem_valid),
      .mem_req_ready_i    (dw_mem_ready),
      .mem_req_pa_o       (dw_mem_pa),
      .mem_req_amo_o      (dw_mem_amo),
      .mem_req_wdata_o    (dw_mem_wdata),
      .mem_rsp_valid_i    (dw_mem_rsp_valid),
      .mem_rsp_data_i     (ptw_rsp_data_i),
      .mem_rsp_err_i      (ptw_rsp_err_eff),
      .busy_o             (dw_busy)
  );

  openpif_ptw u_ptw_i (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .req_valid_i        (iw_req_valid),
      .req_ready_o        (iw_req_ready),
      .req_va_i           (eng_va_q),
      .req_acc_i          (MMU_ACC_FETCH),
      .i_satp_mode        (i_satp_mode),
      .i_satp_asid        (i_satp_asid),
      .i_satp_ppn         (i_satp_ppn),
      .i_menvcfg_adue     (i_menvcfg_adue),
      .i_menvcfg_pbmte    (i_menvcfg_pbmte),
      .done_valid_o       (iw_done_valid),
      .done_ready_i       (iw_done_ready),
      .done_entry_o       (iw_done_entry),
      .fault_valid_o      (iw_fault_valid),
      .fault_kind_o       (iw_fault_kind),
      .fault_cause_o      (iw_fault_cause),
      .mem_req_valid_o    (iw_mem_valid),
      .mem_req_ready_i    (iw_mem_ready),
      .mem_req_pa_o       (iw_mem_pa),
      .mem_req_amo_o      (iw_mem_amo),
      .mem_req_wdata_o    (iw_mem_wdata),
      .mem_rsp_valid_i    (iw_mem_rsp_valid),
      .mem_rsp_data_i     (ptw_rsp_data_i),
      .mem_rsp_err_i      (ptw_rsp_err_eff),
      .busy_o             (iw_busy)
  );
