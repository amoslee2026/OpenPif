// =============================================================================
// openpif_lsu_vmem.svh — RVV S3：向量访存组引擎的接线与环境判据
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增层次）：
//   1) `vec_env_idle`：标量内存子系统「静默」判据 —— 受理一条向量组请求的
//      前提（比屏障排空多要求：无 E1/M1 在飞、无 nc 事务、无 AMO 窗口）；
//   2) `vec_go` / `vec_blk`：受理拍与占用窗口。`vec_blk=1` 期间新标量发射、
//      LQ 重放、L1D 读/写请求一律压后 —— 保证一条向量访存指令的组与标量访存
//      之间没有可观察的乱序（顺序契约见 openpif_lsu_vec_mem 头注释 V-2）；
//   3) `u_vec_mem` 实例与 DTLB/L1D 端口的占用逻辑（标量优先）。
//
// 默认档（`ENABLE_RVV=0`）：core_top 把 `vec_req_valid` 恒接 0 ⇒ `vec_go=0`、
//   `vec_busy=0`、`vec_blk=0`，标量路径逐位不变。
//
// 时钟/复位：clk_i 单时钟，rst_n_i 异步置位/同步释放。
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
// =============================================================================
  // ---- 端口别名（端口名带 _i/_o；本切片内部用无后缀名）-------------------
  assign vec_req_valid     = vec_req_valid_i;
  assign vec_req_we        = vec_req_we_i;
  assign vec_req_va        = vec_req_va_i;
  assign vec_req_nbytes    = vec_req_nbytes_i;
  assign vec_req_wdata     = vec_req_wdata_i;
  assign vec_req_be        = vec_req_be_i;
  assign vec_req_elem_idx  = vec_req_elem_idx_i;
  // 组**受理**门：向量组引擎不占 SQ/LQ，它一旦开始发 L1D 请求就与标量 store 的
  // drain 竞争同一个写口/行，而两者之间没有硬件仲裁（旧代码只把 env_idle 用在
  // `vec_blk` 上 ⇒ 等于没挡：m5_rvv_lmul T1 实测 8 条 sw 还在 drain 时向量组就被
  // 受理，读到 0）。因此把受理本身压在「标量面静默」上：无在飞 drain、SQ 里没有
  // 已退休未写回的 store、无 L1D MSHR/AMO/nc/CMO、引擎自身空闲。
  //   **必须同时门控进引擎的 valid**：引擎的 FIFO ready 只表示"有空位"，
  //   若只挡上游 ready，引擎照样入队而定序器以为没被受理 ⇒ 同一元素重复入队。
  logic vec_accept_ok;
  assign vec_accept_ok     = vec_env_idle && !vec_busy;
  assign vec_req_ready_o   = vec_req_ready && vec_accept_ok;
  assign vec_req_v_gated   = vec_req_valid && vec_accept_ok;
  assign vec_rsp_ready     = vec_rsp_ready_i;
  assign vec_rsp_valid_o   = vec_rsp_valid;
  assign vec_rsp_rdata_o   = vec_rsp_rdata;
  assign vec_rsp_be_o      = vec_rsp_be;
  assign vec_rsp_elem_idx_o = vec_rsp_elem_idx;
  assign vec_rsp_fault_o   = vec_rsp_fault;
  assign vec_rsp_cause_o   = vec_rsp_cause;
  assign vec_rsp_tval_o    = vec_rsp_tval;
  assign vec_rsp_fault_boff_o = vec_rsp_fault_boff;

  // 标量内存子系统静默：比 `bar_done_base` 更严（连 LQ 保守阻塞也算占用）。
  //   `sq_bar_ok` = 无「已退休未写回」store 且写口无在途（I-12）；LQ 侧只需
  //   没有在飞/重放项 —— 由 `pipe_busy`/`lq_blk`/`lq_rpl_v` 一起覆盖。
  //   不把 `flush_valid_i` 算进静默判据：向量 op 不在标量 ROB 里（非投机点），
  //   全局 flush 只清年轻标量项；把 flush 算进来会让"取指自环每拍冲刷"的前端
  //   长期饿死向量口（核级 m4_vmem 实测）。
  assign vec_env_idle = !pipe_busy && !nc_gate && !amo_busy && !bar_pending_q &&
                        !l1d_mshr_full && sq_bar_ok && !sq_cmt_pend && !lq_blk &&
                        !l1d_cmo_req && !line_cmo_req_i;

  // 受理拍：标量发射口本拍无候选（否则同一拍进入标量与向量两条通路）。
  assign vec_go = vec_req_valid && vec_env_idle && !vec_busy &&
                  !issue_valid_i[0] && !issue_valid_i[1] && !lq_rpl_v &&
                  !amo_pre;

  // 占用窗口：从受理拍到该组响应被取走。窗口内阻塞一切新标量访存。
  assign vec_blk = vec_busy | vec_go;

  // ---- L1D 端口占用（标量优先）-------------------------------------------
  // load 只用 lane0 读口：本拍标量 lane0 有（哪怕尚未受理的）读请求时让路。
  assign vec_ld_go = vec_ld_v && !ld_req_v[0];
  assign vec_ld_r  = ld_req_r[0] && vec_ld_go;
  // store 只占唯一写口：标量 drain 在途（`l1d_st_v`）时让路。
  assign vec_st_go = vec_st_v && !l1d_st_v;
  assign vec_st_r  = l1d_st_r && vec_st_go;

  openpif_lsu_vec_mem u_vec_mem (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .vec_req_valid_i    (vec_req_v_gated),
      .vec_req_ready_o    (vec_req_ready),
      .vec_req_we_i       (vec_req_we),
      .vec_req_va_i       (vec_req_va),
      .vec_req_nbytes_i   (vec_req_nbytes),
      .vec_req_wdata_i    (vec_req_wdata),
      .vec_req_be_i       (vec_req_be),
      .vec_req_elem_idx_i (vec_req_elem_idx),
      .vec_rsp_valid_o    (vec_rsp_valid),
      .vec_rsp_ready_i    (vec_rsp_ready),
      .vec_rsp_rdata_o    (vec_rsp_rdata),
      .vec_rsp_be_o       (vec_rsp_be),
      .vec_rsp_elem_idx_o (vec_rsp_elem_idx),
      .vec_rsp_fault_o    (vec_rsp_fault),
      .vec_rsp_cause_o    (vec_rsp_cause),
      .vec_rsp_tval_o     (vec_rsp_tval),
      .vec_rsp_fault_boff_o (vec_rsp_fault_boff),
      .vec_tlb_v_o        (vec_tlb_v),
      .vec_tlb_va_o       (vec_tlb_va),
      .vec_tlb_acc_o      (vec_tlb_acc),
      .vec_tlb_ok_i       (vec_tlb_ok),
      .vec_tlb_pa_i       (vec_tlb_pa),
      .vec_tlb_fault_i    (vec_tlb_fault),
      .vec_tlb_cause_i    (vec_tlb_cause),
      .vec_tlb_tval_i     (vec_tlb_tval),
      .vec_tlb_attr_i     (vec_tlb_attr),
      .vec_ld_v_o         (vec_ld_v),
      .vec_ld_ready_i     (vec_ld_r),
      .vec_ld_pa_o        (vec_ld_pa),
      .vec_ld_off_o       (vec_ld_off),
      .vec_ld_nbytes_o    (vec_ld_nbytes),
      .vec_ld_rsp_v_i     (ld_rsp_v[0]),
      .vec_ld_rsp_hit_i   (ld_rsp_hit[0]),
      .vec_ld_rsp_win_i   (ld_rsp_win[0][127:0]),
      .vec_st_v_o         (vec_st_v),
      .vec_st_ready_i     (vec_st_r),
      .vec_st_pa_o        (vec_st_pa),
      .vec_st_data_o      (vec_st_data),
      .vec_st_be_o        (vec_st_be),
      .vec_st_done_i      (l1d_st_done),
      .vec_st_miss_i      (l1d_st_miss),
      .fill_done_i        (l1d_fill_v),
      .vec_busy_o         (vec_busy)
  );
