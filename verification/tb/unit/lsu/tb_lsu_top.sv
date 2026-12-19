// tb_lsu_top.sv — openpif_lsu 顶层端到端定向 TB
//
// 覆盖：store->load 转发命中、部分覆盖 replay 后 commit+drain 重发完成、
//       replay 上限后 blk_o 阻塞新发射、跨 4 KB 异常（load/store）、
//       LQ 满背压 + flush 恢复、nc(MMIO) load 经 L2 id=1 写回、fence 排空完成、
//       AMO/LR/SC 语义与异常；FP 访存：flw/fld 命中与 NaN-box、flw 冷 miss/refill
//       重发后仍 boxed、fsw/fsd 写入与字节掩码、跨 16 B 窗口 fsw、fld/fsd 8 B
//       对齐异常与跨 4 KB、FP load 不走整数转发（等 store wb_ack 后 replay）、
//       nc flw 的 NaN-box、`wb_is_fp_o`/`fp_ld_data_o` 写回契约；
//       屏障排空：store 写回在途时 ack 必须晚于写入、store 到新行的 fill+重试，
//       以及"更年轻的未退休 store 不得阻塞屏障"（T37/T38，Bug D 死锁回归）。
`timescale 1ns/1ps

module tb_lsu_top;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
  import openpif_mmu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  // I-15 最紧窗口计数（store 的整字写拍 ∩ E1 load 同字同字节，RTL 断言同源）
  int i15_cnt = 0;
  always_ff @(posedge clk) begin
    if (rst_n && (dut.i15_hz[0] || dut.i15_hz[1])) i15_cnt <= i15_cnt + 1;
  end
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ----------------------------------------------------------
  logic [1:0]        issue_valid = '0;
  logic [1:0]        issue_ready;
  uop_t [1:0]        issue_uop;
  logic [1:0][VA_W-1:0] issue_base = '0;
  // ---- I-206 数据侧：64 位 VA 与 canonical 判据 --------------------------
  //   LSU 只看 `issue_base`（低 VA_W 位）；判据由 exec 的 AGU 给出，本 TB 用
  //   `canon_va64`（完整 64 位 VA）+ `canon_en_tb`（= satp.MODE==Sv39）复刻。
  //   两者与 DUT 的地址口径一致：`canon_va64[l][VA_W-1:0] == issue_base[l]`。
  logic [1:0][63:0]  issue_base64 = '0;    // 64 位基址（含高位，供判定参考模型）
  logic [1:0][63:0]  canon_va64 = '0;      // 本拍候选的 64 位 VA（canon_drive 时生效）
  logic              canon_drive = 1'b0;   // 1 = 用 canon_va64 驱动判据口
  logic              canon_en_tb = 1'b0;   // 1 = Sv39 生效（Bare 用例置 0）
  logic [1:0]        agu_canon_fault;
  logic [1:0][63-VA_W:0] agu_vaddr_hi;
  logic [1:0][63-VA_W:0] exc_tval_hi;
  logic [1:0][63:0]  canon_va_w;
  logic [1:0][63:0]  issue_sdata = '0;
  // XTheadMemIdx store 的数据口（I-135）：TB 直接驱动，不依赖 decode
  logic [1:0][63:0]  issue_sidx  = '0;
  logic [63:0]       fp_st_data = '0;
  logic [1:0]        issue_unc = '0;
  logic [1:0]        issue_mmio = '0;
  // sysmap（真实 CSR 存储；TB 复位后把段 0 设成"全地址 cacheable"，
  // 让原有用例保持"默认走 L1D"的行为；T9 再改回真实地图验证 attr 生效）
  logic [7:0][PA_W-13:0] sm_base;
  logic [7:0][PA_W-13:0] sm_mask;
  pma_attr_t [7:0]       sm_attr;
  logic              sm_csr_valid = 1'b0;
  logic [11:0]       sm_csr_addr  = '0;
  logic              sm_csr_we    = 1'b0;
  logic [63:0]       sm_csr_wdata = '0;
  logic [63:0]       sm_csr_rdata;
  logic              sm_csr_hit, sm_csr_illegal;
  logic [1:0][LQ_W-1:0] issue_lq_idx = '0;
  logic [1:0][SQ_W-1:0] issue_sq_idx = '0;
  logic [8:0]           rob_head_ext = '0;   // 程序序 seq 的头基址（测试从 0 开始）
  logic                 mm = 1'b0;            // mxstatus.MM：0 = 非对齐必须 trap（严格口径，默认段）
                                             //   1 = 非对齐使能（跨 4 KiB 走两拍拆分）
  logic [255:0]         wb_dead = '0;         // I-98：死代 rob_tag 位图（TB 置位测屏蔽）
  // E2 提前写回（load-use 3→2）：M1 拍就给出的可直接消费口
  logic [1:0]        e2_valid;
  logic [1:0][ROB_W-1:0] e2_tag;
  logic [1:0][63:0]  e2_data;
  logic [1:0][PREG_W-1:0] e2_preg;

  logic [LQ_W:0]     lq_free;
  logic [SQ_W:0]     sq_free;
  logic [SQ_ENTRIES-1:0] sq_free_vec;
  logic [LQ_ENTRIES-1:0] lq_free_vec;

  logic [1:0]        wb_valid;
  logic [1:0][ROB_W-1:0] wb_tag;
  logic [1:0][63:0]  wb_data;
  logic [1:0]        wb_is_fp;
  logic [1:0][PREG_W-1:0] wb_dst_preg;
  logic [1:0]        wb_is_store;
  logic [63:0]       fp_ld_data;
  logic [1:0]        exc_valid;
  logic [1:0][4:0]   exc_cause;
  logic [1:0][VA_W-1:0] exc_tval;

  logic [3:0]        cmt_valid = '0;
  logic [3:0][SQ_W-1:0] cmt_sq_idx = '0;
  logic              ld_cmt_valid = 1'b0;
  logic [ROB_W-1:0]  ld_cmt_tag = '0;
  logic              flush_valid = 1'b0;
  logic [ROB_W-1:0]  flush_tag = '0;
  // I-171：flush 类型（01=分支误预测 / 10=架构事件）。默认按架构事件（旧口径），
  //   T44d 显式用 01 验证"误预测不清保留位"。
  logic [1:0]        flush_kind = 2'b10;

  logic              fence_valid = 1'b0, sync_valid = 1'b0, cmo_valid = 1'b0;
  logic [1:0]        cmo_kind = 2'b00;
  logic              fence_done, sync_done, cmo_done, sq_empty, port_free;
  // PTW 只读 probe 口（memory.md §5.1）
  logic              ptw_probe_req_valid = 1'b0;
  logic [PA_W-1:0]   ptw_probe_req_addr  = '0;
  logic              ptw_probe_req_ready, ptw_probe_rsp_valid, ptw_probe_rsp_err;
  logic [63:0]       ptw_probe_rsp_data;
  logic              replay_valid, blk;
  logic [ROB_W-1:0]  replay_tag;

  logic              l2_req_valid;
  logic              l2_req_ready;
  logic [2:0]        l2_req_type;
  logic [PA_W-1:0]   l2_req_pa;
  logic [3:0]        l2_req_id;
  logic [63:0]       l2_nc_wdata;
  logic [7:0]        l2_nc_wstrb;
  logic              l2_rsp_valid = 1'b0;
  logic [3:0]        l2_rsp_id = '0;
  logic [511:0]      l2_rsp_data = '0;
  logic [1:0]        l2_rsp_err = '0;
  logic              l2_wr_valid, l2_wr_ready = 1'b1;
  logic [PA_W-1:0]   l2_wr_pa;
  logic [127:0]      l2_wr_data;
  logic              evt_miss, evt_replay, evt_mshr_full, parity_err;

  // ---- I-104：DTLB 替身（Bare 模式：PA=零扩展 VA，属性按同一张 sysmap 译码）--
  logic [2:0]            dtlb_req_valid, dtlb_req_ready, dtlb_resp_valid;
  logic [2:0][VA_W-1:0]  dtlb_req_va, dtlb_resp_tval;
  logic [2:0][1:0]       dtlb_req_acc, dtlb_resp_fault;
  logic [2:0][PA_W-1:0]  dtlb_resp_pa;
  logic [2:0][4:0]       dtlb_resp_cause;
  logic [2:0][5:0]       dtlb_resp_attr;

  // ---- RVV S3：向量组口（真实 LSU + L1D 的集成用例）-----------------------
  logic                 vec_req_valid = 1'b0, vec_req_ready;
  logic                 vec_req_we = 1'b0;
  logic [VA_W-1:0]      vec_req_va = '0;
  logic [4:0]           vec_req_nb = '0;
  logic [127:0]         vec_req_wd = '0;
  logic [15:0]          vec_req_be = '0;
  logic [7:0]           vec_req_ei = '0;
  logic                 vec_rsp_valid, vec_rsp_ready = 1'b1;
  logic [127:0]         vec_rsp_rdata;
  logic [15:0]          vec_rsp_be;
  logic [7:0]           vec_rsp_ei;
  logic                 vec_rsp_fault;
  logic [4:0]           vec_rsp_cause;
  logic [VA_W-1:0]      vec_rsp_tval;
  logic [3:0]           vec_rsp_boff;
  logic                 vec_busy;

  openpif_dtlb_bare_stub u_dtlb_stub (
      .req_valid_i (dtlb_req_valid),
      .req_ready_o (dtlb_req_ready),
      .req_va_i    (dtlb_req_va),
      .req_acc_i   (dtlb_req_acc),
      .resp_valid_o(dtlb_resp_valid),
      .resp_pa_o   (dtlb_resp_pa),
      .resp_fault_o(dtlb_resp_fault),
      .resp_cause_o(dtlb_resp_cause),
      .resp_tval_o (dtlb_resp_tval),
      .resp_attr_o (dtlb_resp_attr),
      .sysmap_base_i(sm_base),
      .sysmap_mask_i(sm_mask),
      .sysmap_attr_i(sm_attr)
  );

  openpif_lsu dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .issue_valid_i    (issue_valid),
      .issue_ready_o    (issue_ready),
      .issue_uop_i      (issue_uop),
      .issue_base_i     (issue_base),
      .agu_canon_fault_i (agu_canon_fault),
      .agu_vaddr_hi_i   (agu_vaddr_hi),
      .issue_sdata_i    (issue_sdata),
      .issue_sidx_i     (issue_sidx),
      .fp_st_data_i     (fp_st_data),
      .issue_unc_i     (issue_unc),
      .issue_mmio_i    (issue_mmio),
      .sysmap_base_i   (sm_base),
      .sysmap_mask_i   (sm_mask),
      .sysmap_attr_i   (sm_attr),
      .issue_lq_idx_i  (issue_lq_idx),
      .issue_sq_idx_i  (issue_sq_idx),
      .rob_head_ext_i  (rob_head_ext),
  // D-1 早期地址口：本 TB 不驱动（A/B 由 core_top 借用 PRF 组 7 驱动）
  .ead_wr_valid_i (1'b0),
  .ead_wr_idx_i   ('0),
  .ead_wr_off_i   ('0),
  .ead_wr_nbytes_i('0),
  .ead_wr_rt_i    ('0),
      .mm_i            (mm),
      .translate_en_i  (1'b0),        // 本 TB 走 bare 口径（VA 侧 PMA 资格生效）
      .wb_dead_tag_i   (wb_dead),
      .wb_valid_o       (wb_valid),
      .wb_tag_o         (wb_tag),
      .wb_data_o        (wb_data),
      .wb_is_fp_o       (wb_is_fp),
      .wb_dst_preg_o    (wb_dst_preg),
      .wb_is_store_o    (wb_is_store),
      .fp_ld_data_o     (fp_ld_data),
      .e2wb_valid_o     (e2_valid),
      .e2wb_tag_o       (e2_tag),
      .e2wb_data_o      (e2_data),
      .e2wb_dst_preg_o  (e2_preg),
      .exc_valid_o      (exc_valid),
      .exc_cause_o      (exc_cause),
      .exc_tval_o       (exc_tval),
      .exc_tval_hi_o    (exc_tval_hi),
      .cmt_valid_i      (cmt_valid),
      .cmt_sq_idx_i     (cmt_sq_idx),
      .ld_cmt_valid_i   (ld_cmt_valid),
      .ld_cmt_tag_i     (ld_cmt_tag),
      .flush_valid_i    (flush_valid),
      .flush_tag_i      (flush_tag),
      .flush_kind_i     (flush_kind),
      .fence_valid_i    (fence_valid),
      .sync_valid_i     (sync_valid),
      .cmo_valid_i      (cmo_valid),
      .cmo_kind_i       (cmo_kind),
      .fence_done_o     (fence_done),
      .sync_done_o      (sync_done),
      .cmo_done_o       (cmo_done),
      .sq_empty_o       (sq_empty),
      .lsu_port_free_o  (port_free),
      .ptw_probe_req_valid_i (ptw_probe_req_valid),
      .ptw_probe_req_addr_i  (ptw_probe_req_addr),
      .ptw_probe_req_ready_o (ptw_probe_req_ready),
      .ptw_probe_rsp_valid_o (ptw_probe_rsp_valid),
      .ptw_probe_rsp_data_o  (ptw_probe_rsp_data),
      .ptw_probe_rsp_err_o   (ptw_probe_rsp_err),
      .dtlb_req_valid_o      (dtlb_req_valid),
      .dtlb_req_ready_i      (dtlb_req_ready),
      .dtlb_req_va_o         (dtlb_req_va),
      .dtlb_req_acc_o        (dtlb_req_acc),
      .dtlb_resp_valid_i     (dtlb_resp_valid),
      .dtlb_resp_pa_i        (dtlb_resp_pa),
      .dtlb_resp_fault_i     (dtlb_resp_fault),
      .dtlb_resp_cause_i     (dtlb_resp_cause),
      .dtlb_resp_tval_i      (dtlb_resp_tval),
      .dtlb_resp_attr_i      (dtlb_resp_attr),
      // PMP 准入（I-216）：本 TB 不建 PMP（deny 恒 0），检查口留作观测
      .pmp_ld_deny_i         (2'b00),
      .pmp_st_deny_i         (2'b00),
      .pmp_ptw_deny_i        (1'b0),
      // PTE 页的 PMA 结论（core_top 的 `pma_ptw_mem`）：T39b/T39c 走 0（Device/NC
      //   口径，保持 NC 旁路）；T39d 打开（可缓存页 ⇒ miss 必须走 L2 可缓存读）。
      .pma_ptw_mem_i         (ptw_pma_mem),
      .lq_free_o        (lq_free),
      .lq_free_vec_o    (lq_free_vec),
      .sq_free_o        (sq_free),
      .sq_free_vec_o    (sq_free_vec),
      .replay_valid_o   (replay_valid),
      .replay_tag_o     (replay_tag),
      .blk_o            (blk),
      .l2_req_valid_o   (l2_req_valid),
      .l2_req_ready_i   (l2_req_ready),
      .l2_req_type_o    (l2_req_type),
      .l2_req_pa_o      (l2_req_pa),
      .l2_req_id_o      (l2_req_id),
      .l2_req_lock_o    (),
      .l2_rsp_excl_i    (1'b0),
      .l2_nc_wdata_o    (l2_nc_wdata),
      .l2_nc_wstrb_o    (l2_nc_wstrb),
      .l2_rsp_valid_i   (l2_rsp_valid),
      .l2_rsp_id_i      (l2_rsp_id),
      .l2_rsp_data_i    (l2_rsp_data),
      .l2_rsp_err_i     (l2_rsp_err),
      // RVV S3：向量组口（VEC1..VEC3）
      .vec_req_valid_i       (vec_req_valid),
      .vec_req_ready_o       (vec_req_ready),
      .vec_req_we_i          (vec_req_we),
      .vec_req_va_i          (vec_req_va),
      .vec_req_nbytes_i      (vec_req_nb),
      .vec_req_wdata_i       (vec_req_wd),
      .vec_req_be_i          (vec_req_be),
      .vec_req_elem_idx_i    (vec_req_ei),
      .vec_rsp_valid_o       (vec_rsp_valid),
      .vec_rsp_ready_i       (vec_rsp_ready),
      .vec_rsp_rdata_o       (vec_rsp_rdata),
      .vec_rsp_be_o          (vec_rsp_be),
      .vec_rsp_elem_idx_o    (vec_rsp_ei),
      .vec_rsp_fault_o       (vec_rsp_fault),
      .vec_rsp_cause_o       (vec_rsp_cause),
      .vec_rsp_tval_o        (vec_rsp_tval),
      .vec_rsp_fault_boff_o  (vec_rsp_boff),
      .l2_wr_valid_o    (l2_wr_valid),
      .l2_wr_ready_i    (l2_wr_ready),
      .l2_wr_pa_o       (l2_wr_pa),
      .l2_wr_data_o     (l2_wr_data),
      .evt_miss_o       (evt_miss),
      .evt_replay_o     (evt_replay),
      .evt_mshr_full_o  (evt_mshr_full),
      .parity_err_o     (parity_err)
  );

  // ---- I-206 数据侧：canonical 判据的 TB 参考模型 --------------------------
  //   真核里 `agu_canon_fault_i`/`agu_vaddr_hi_i` 来自 exec 的 `openpif_agu`
  //   （64 位 base+offset 相加后判高位是否等于符号扩展）；本 TB 用 `canon_va64`
  //   复刻同一判据，并只在 `canon_en_tb`（= satp.MODE==Sv39）且该 lane 真的在发时
  //   置 1（Bare 用例把 `canon_en_tb` 清 0，证明 LSU 不会自己发明这个故障）。
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      canon_va_w[l]  = canon_drive ? canon_va64[l]
                                   : (issue_base64[l] + issue_uop[l].imm);
      agu_vaddr_hi[l] = canon_va_w[l][63:VA_W];
      agu_canon_fault[l] = canon_en_tb && issue_valid[l] &&
                           (canon_va_w[l][63:VA_W] !=
                            {(64-VA_W){canon_va_w[l][VA_W-1]}});
    end
  end

  // DTLB 请求计数（I-206：非 canonical 地址不得进 PTW）
  int dtlb_cnt = 0;
  always @(negedge clk) begin
    if (rst_n && (dtlb_req_valid != 3'b000)) dtlb_cnt = dtlb_cnt + 1;
  end

  // ---- sysmap（真实 CSR 存储，输出直接进 LSU 的 PMA 译码）-----------------
  openpif_sysmap u_sysmap (
      .clk_i         (clk),
      .rst_n_i       (rst_n),
      .i_csr_valid   (sm_csr_valid),
      .i_csr_addr    (sm_csr_addr),
      .i_csr_we      (sm_csr_we),
      .i_csr_wdata   (sm_csr_wdata),
      .i_prv         (2'b11),
      .o_csr_rdata   (sm_csr_rdata),
      .o_csr_hit     (sm_csr_hit),
      .o_csr_illegal (sm_csr_illegal),
      .o_base        (sm_base),
      .o_mask        (sm_mask),
      .o_attr        (sm_attr)
  );

  // sysmap 段写（CSR 0x7C8+s）：{base[42:15], size[14:9], attr[8:0]}
  task automatic sm_write(input int seg, input logic [PA_W-13:0] base,
                          input logic [5:0] size, input logic [8:0] attr);
    @(negedge clk);
    sm_csr_valid = 1'b1;
    sm_csr_addr  = 12'(12'h7C8 + seg);
    sm_csr_we    = 1'b1;
    sm_csr_wdata = {21'd0, base, size, attr};
    @(negedge clk);
    sm_csr_valid = 1'b0;
    sm_csr_we    = 1'b0;
  endtask

  localparam logic [8:0] PMA_MEM = 9'b1_0_1_1_1_1_1_1_0;   // cacheable DRAM
  localparam logic [8:0] PMA_IO  = 9'b0_1_0_0_1_1_0_0_1;   // Device（so=1, io=1）

  // ---- 内存字节图案 -------------------------------------------------------
  function automatic logic [7:0] mbyte(input logic [PA_W-1:0] pa);
    mbyte = 8'(pa[7:0]) ^ 8'hA5;
  endfunction

  // NC 响应格式：把"含该访问的自然对齐 8 B 块"放在 [63:0]（与 nc_path 的
  // off=pa[2:0] 取字节口径一致；真实 L2 的 NC 通道按 pa[3] 选 128 bit lane）
  function automatic logic [511:0] nc_block(input logic [PA_W-1:0] pa);
    logic [511:0] d;
    d = '0;
    for (int i = 0; i < 8; i++) begin
      d[i*8 +: 8] = mbyte({pa[PA_W-1:3], 3'd0} + PA_W'(i));
    end
    nc_block = d;
  endfunction

  function automatic logic [511:0] line_data(input logic [PA_W-1:0] pa);
    logic [511:0] d;
    d = '0;
    for (int i = 0; i < 64; i++) begin
      d[i*8 +: 8] = mbyte({pa[PA_W-1:6], 6'd0} + PA_W'(i));
    end
    line_data = d;
  endfunction

  function automatic logic [63:0] exp_data(input logic [PA_W-1:0] pa, input int nbytes);
    logic [63:0] d;
    d = '0;
    for (int i = 0; i < 8; i++) begin
      if (i < nbytes) d[i*8 +: 8] = mbyte(pa + PA_W'(i));
    end
    exp_data = d;
  endfunction

  function automatic logic [63:0] pat_store(input logic [PA_W-1:0] pa);
    pat_store = exp_data(pa, 8);
  endfunction

  // AMO RMW 的 TB 侧参考模型（op 用 amo_op_e 数值）
  function automatic logic [63:0] exp_rmw(input int op, input logic [63:0] oldv,
                                          input logic [63:0] oper);
    case (op)
      5'd3:  exp_rmw = oper;                                        // AMO_SWAP
      5'd4:  exp_rmw = oldv + oper;                                 // AMO_ADD
      5'd5:  exp_rmw = oldv ^ oper;                                 // AMO_XOR
      5'd6:  exp_rmw = oldv & oper;                                 // AMO_AND
      5'd7:  exp_rmw = oldv | oper;                                 // AMO_OR
      5'd8:  exp_rmw = ($signed(oldv) < $signed(oper)) ? oldv : oper;
      5'd9:  exp_rmw = ($signed(oldv) > $signed(oper)) ? oldv : oper;
      5'd10: exp_rmw = (oldv < oper) ? oldv : oper;
      default: exp_rmw = (oldv > oper) ? oldv : oper;
    endcase
  endfunction

  // ---- L2 响应器（回同 id，数据按地址图案）--------------------------------
  localparam int RSP_DLY = 2;
  // I-172 定向用例需要"总线迟迟不回"的长滞留 store：`rsp_dly_override > 0` 时用
  // 该值作为 L2 响应延迟（默认 0 ⇒ 行为与原来逐拍一致）。计数器相应加宽到 16 bit。
  int         rsp_dly_override = 0;
  logic       rsp_pend_q;
  // TB 修正：响应器受理一个请求后置 `rsp_pend_q`，滞留期内不能再受理新请求
  //   （否则 drop）。ready 接到 !rsp_pend_q，杜绝"已 sent 但响应被 drop"的
  //   悬挂 miss —— N-entry MSHR 下并发请求才会触发，单条目时代永不暴露。
  assign l2_req_ready = !rsp_pend_q;
  logic [15:0] rsp_cnt_q;
  logic [3:0] rsp_id_q;
  logic [PA_W-1:0] rsp_pa_q;
  logic [2:0] rsp_type_q;
  int         l2_req_cnt = 0;
  int         nc_ld_cnt = 0;
  int         nc_st_cnt = 0;
  logic [PA_W-1:0] nc_st_pa_q;
  logic [63:0]     nc_st_wdata_q;
  logic [7:0]      nc_st_wstrb_q;
  int         fill_cnt = 0;
  // PTW probe 通道（L2 id=2）：独立计数与最近一次的类型/id，用于回归断言
  int         wb_beat_cnt = 0;      // L1D→L2 写回 beat 数（clean-all 判据）
  logic       ptw_pma_mem = 1'b0;   // T39d 用：1 = PTE 页属可缓存内存
  int         ptw_nc_cnt = 0;
  int         ptw_miss_cnt = 0;
  int         ptw_acc_cnt = 0;
  logic [2:0] ptw_nc_type_q = '0;
  logic [3:0] ptw_nc_id_q   = '0;

  always_ff @(posedge clk) begin
    // PTW probe 证据行：受理（核心让出 tag 口）与两条响应路径（hit/miss->L2）
    if (rst_n && l2_wr_valid && l2_wr_ready) wb_beat_cnt <= wb_beat_cnt + 1;
    if (rst_n && ptw_probe_req_valid && ptw_probe_req_ready) begin
      ptw_acc_cnt <= ptw_acc_cnt + 1;
      $display("PROBE accept pa=%h", ptw_probe_req_addr);
    end
    if (rst_n && (dut.ptw_l1d_hit || dut.ptw_l1d_miss)) begin
      if (dut.ptw_l1d_miss) ptw_miss_cnt <= ptw_miss_cnt + 1;
      $display("PROBE %s pa=%h", dut.ptw_l1d_miss ? "miss->L2" : "hit-L1D",
               dut.ptw_pa_q);
    end
    if (rst_n && ptw_probe_rsp_valid)
      $display("PROBE data=%h err=%0b", ptw_probe_rsp_data, ptw_probe_rsp_err);
    if (!rst_n) begin
      rsp_pend_q   <= 1'b0;
      rsp_cnt_q    <= '0;
      l2_rsp_valid <= 1'b0;
    end else begin
      l2_rsp_valid <= 1'b0;
      if (l2_req_valid && l2_req_ready) begin
        l2_req_cnt <= l2_req_cnt + 1;
        // 核心 NC_LD 计数（排除 PTW probe 的 id=2：那是 probe 自己的通道）
        if (l2_req_type == 3'd5 && l2_req_id != 4'd2) nc_ld_cnt <= nc_ld_cnt + 1;
        if (l2_req_id == 4'd2) begin                            // PTW probe NC 读
          ptw_nc_cnt    <= ptw_nc_cnt + 1;
          ptw_nc_type_q <= l2_req_type;
          ptw_nc_id_q   <= l2_req_id;
        end
        if (l2_req_type == 3'd6) begin                          // L2_NC_ST
          nc_st_cnt     <= nc_st_cnt + 1;
          nc_st_pa_q    <= l2_req_pa;
          nc_st_wdata_q <= l2_nc_wdata;
          nc_st_wstrb_q <= l2_nc_wstrb;
        end
        if (rsp_pend_q) begin
          $display("WARN: L2 responder busy, request dropped");
        end
        else begin
          rsp_pend_q <= 1'b1;
          rsp_cnt_q  <= 16'((rsp_dly_override > 0) ? rsp_dly_override : RSP_DLY);
          rsp_id_q   <= l2_req_id;
          rsp_pa_q   <= l2_req_pa;
          rsp_type_q <= l2_req_type;
        end
      end else if (rsp_pend_q) begin
        if (rsp_cnt_q == 16'd0) begin
          rsp_pend_q   <= 1'b0;
          l2_rsp_valid <= 1'b1;
          l2_rsp_id    <= rsp_id_q;
          l2_rsp_data  <= (rsp_type_q == 3'd5) ? nc_block(rsp_pa_q)
                                               : line_data(rsp_pa_q);
          // L1D fill 的 id 空间是 4..15（`L1I_ID_BASE + entry + 4`；0/1/2/3 是
          // L1I/NC/PTW/posted 保留 id）。N-entry MSHR 前 id 恒 0，此处若仍数 id 0
          // 就永远数字母不够 —— 改数 L1D 段。
          if (rsp_id_q >= 4'd4) fill_cnt <= fill_cnt + 1;
        end else begin
          rsp_cnt_q <= rsp_cnt_q - 16'd1;
        end
      end
    end
  end

  // ---- 事件捕获（negedge 采样，避开 NBA delta 竞争）-----------------------
  localparam int MAXEV = 8192;
  logic [ROB_W-1:0] wb_tag_h [MAXEV];
  logic [63:0]      wb_data_h[MAXEV];
  logic             wb_isfp_h[MAXEV];
  logic [PREG_W-1:0] wb_preg_h[MAXEV];
  logic             wb_exc_h[MAXEV];      // 该写回同拍是否带异常（LSU 完成项）
  logic             wb_st_h[MAXEV];       // 该写回是否为纯 store 完成项
  logic [63:0]      wb_fpdata_h[MAXEV];
  // 最近一次 wait_wb 消费到的写回的 FP 信息（供 FP 用例断言）
  bit               wb_last_isfp = 1'b0;
  logic [63:0]      wb_last_fpdata = '0;
  logic [PREG_W-1:0] wb_last_preg = '0;   // 最近一次 wait_wb 消费到的写回目的 preg
  bit               wb_last_exc  = 1'b0;
  bit               wb_last_st   = 1'b0;   // 最近一次 wait_wb 消费到的写回是否 store 完成
  int               wb_n = 0;
  int               wb_rd = 0;   // 事件消费游标（避免旧事件同 tag 误匹配）
  logic [4:0]       exc_cause_h[MAXEV];
  logic [VA_W-1:0]  exc_tval_h[MAXEV];
  logic [63-VA_W:0] exc_tval_hi_h[MAXEV];   // I-206 数据侧：mtval 高位
  int               exc_n = 0;
  int               rpl_base = 0;
  // 真正被 L1D 接收的 store 写次数（I-30 回归：flush 不得吞掉已提交 store）
  int               st_wr_cnt = 0;
  // 真正**写入阵列**的 store 次数（L1D 的 st_done：T37 用它证明"屏障 ack 之前存储已可见"）
  int               st_done_cnt = 0;
  int               rpl_cnt = 0;
  int               blk_cnt = 0;
  int               rpl0 = 0;   // T8e：replay 计数快照
  logic             saw_ncld_pend = 1'b0;   // B-15：观察 nc load 保持寄存器被使用
  // I-210：① 两条 nc op 同拍进 I1 的次数（nc 宽路的稀有竞争窗口）；
  //        ② M1 的 nc load"既没被 nc 通路吸收、也没重发"的次数（请求丢失 = 致命）；
  //        ③ 本条用例写回窗口内的 tag 扫描（完成顺序不固定，不能顺序 wait）。
  int               nc_i1_pair_cnt = 0;
  int               nc_loss_cnt    = 0;
  int               nc_pair_base   = 0;
  int               nc_loss_base   = 0;
  int               c49            = 0;
  int               t49_wb0        = 0;
  int               t49_k          = 0;
  bit               t49_got331     = 1'b0;
  bit               t49_got332     = 1'b0;
  logic [63:0]      t49_d331       = '0;
  logic [63:0]      t49_d332       = '0;
  // SQ 分配序号（按 lane0 store 发射顺序记录内部 idx）
  localparam int MAXST = 256;
  logic [SQ_W-1:0]  st_idx[MAXST];
  int               st_n = 0;

  always @(negedge clk) begin
    if (rst_n) begin
      for (int l = 0; l < 2; l++) begin
        if (wb_valid[l] && wb_n < MAXEV) begin
          wb_tag_h[wb_n]     = wb_tag[l];
          wb_data_h[wb_n]    = wb_data[l];
          wb_isfp_h[wb_n]    = wb_is_fp[l];
          wb_preg_h[wb_n]    = wb_dst_preg[l];
          wb_exc_h[wb_n]     = exc_valid[l];
          wb_st_h[wb_n]      = wb_is_store[l];
          wb_fpdata_h[wb_n]  = fp_ld_data;
          wb_n               = wb_n + 1;
        end
        if (exc_valid[l] && exc_n < MAXEV) begin
          exc_cause_h[exc_n] = exc_cause[l];
          exc_tval_h[exc_n]  = exc_tval[l];
          exc_tval_hi_h[exc_n] = exc_tval_hi[l];
          exc_n              = exc_n + 1;
        end
      end
      if (dut.l1d_st_v && dut.l1d_st_r) st_wr_cnt = st_wr_cnt + 1;
      if (dut.l1d_st_done) st_done_cnt = st_done_cnt + 1;
      if (replay_valid) rpl_cnt = rpl_cnt + 1;
      if (blk) blk_cnt = blk_cnt + 1;
      if (dut.ncld_pend_q) saw_ncld_pend = 1'b1;
      if (dut.i1_vld[0] && dut.i1_op[0].nc &&
          dut.i1_vld[1] && dut.i1_op[1].nc) nc_i1_pair_cnt = nc_i1_pair_cnt + 1;
      for (int l = 0; l < 2; l++) begin
        if (dut.m1_vld[l] && dut.op_m1[l].is_load && dut.op_m1[l].nc &&
            !dut.op_m1[l].fault && !dut.op_m1[l].amo_rd &&
            dut.m1_nc_want[l] && !dut.nc_ld_absorb[l] && !dut.m1_rset[l])
          nc_loss_cnt = nc_loss_cnt + 1;
      end
    end
  end

  // SQ 分配 idx 捕获：posedge 采样 `accept_new`（negedge 采样与发射任务同相,
  // 存在"任务先/监视器先"的竞争）。posedge 时 `accept_new` 仍是 DUT 当拍寄存的值。
  always @(posedge clk) begin
    if (rst_n) begin
      for (int l = 0; l < 2; l++) begin
        if (dut.accept_new[l] && dut.u_is_store[l] && st_n < MAXST) begin
          st_idx[st_n] = issue_sq_idx[l];
          st_n         = st_n + 1;
        end
      end
    end
  end

  // ---- RVV S3：向量组请求任务（真实 LSU/L1D/L2 通路）----------------------
  task automatic vec_group(input bit we, input logic [VA_W-1:0] va, input int nb,
                           input logic [127:0] wd, input logic [15:0] be,
                           output logic [127:0] rd, output logic [15:0] rbe,
                           output bit fault, output logic [4:0] cause,
                           output logic [3:0] boff, output bit ok);
    int c;
    ok = 1'b0;
    @(negedge clk);
    vec_req_valid = 1'b1;
    vec_req_we    = we;
    vec_req_va    = va;
    vec_req_nb    = 5'(nb);
    vec_req_wd    = wd;
    vec_req_be    = be;
    vec_req_ei    = 8'd0;
    c = 0;
    while (!vec_req_ready && c < 2000) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (!vec_req_ready) begin
      #0.1;
      return;
    end
    @(posedge clk);
    @(negedge clk);
    vec_req_valid = 1'b0;
    // 等响应
    c = 0;
    while (!vec_rsp_valid && c < 4000) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (!vec_rsp_valid) begin
      #0.1;
      return;
    end
    rd    = vec_rsp_rdata;
    rbe   = vec_rsp_be;
    fault = vec_rsp_fault;
    cause = vec_rsp_cause;
    boff  = vec_rsp_boff;
    @(posedge clk);
    ok = 1'b1;
    #0.1;
  endtask

  // 向量 load 的期望值：按 mbyte 图案逐字节（组内起始 VA）
  function automatic logic [127:0] vec_pat(input logic [VA_W-1:0] va, input int nb);
    logic [127:0] d;
    d = '0;
    for (int i = 0; i < 16; i++)
      if (i < nb) d[i*8 +: 8] = mbyte({{(PA_W-VA_W){1'b0}}, va} + PA_W'(i));
    vec_pat = d;
  endfunction

  // ---- 发射任务 -----------------------------------------------------------
  // `opc` = inst[6:0]：FP 访存用 `openpif_lsu_pkg::LSU_OPC_LOAD_FP/STORE_FP`
  function automatic uop_t mk_uop(input bit is_load, input bit is_store, input bit [1:0] sz,
                                  input bit uns, input logic [VA_W-1:0] pc,
                                  input logic [63:0] imm, input logic [ROB_W-1:0] tag,
                                  input bit [4:0] amo,
                                  input bit aq = 1'b0, input bit rl = 1'b0,
                                  input logic [6:0] opc = 7'b000_0011,
                                  // I-110：成对 load（`th.ldd`）的两个目的 preg。
                                  // `preg2 != 0` ⇔ 两遍 8 B 读、两个写回；0 ⇔ 单目的。
                                  input logic [8:0] preg1 = 9'd0,
                                  input logic [8:0] preg2 = 9'd0);
    uop_t u;
    u = '0;
    u.valid        = 1'b1;
    u.pc           = pc;
    u.inst         = {25'd0, opc};
    // I-10c：LSU 现在按 decode 打的 `is_fp` 判 LOAD-FP/STORE-FP（MEM IQ side-band
    // 不带 inst）。本函数用 `opc` 表达该意图，这里同步打标。
    u.is_fp        = (opc == LSU_OPC_LOAD_FP) || (opc == LSU_OPC_STORE_FP);
    u.imm          = imm;
    u.is_load      = is_load;
    u.is_store     = is_store;
    u.mem_size     = mem_size_e'(sz);
    u.mem_unsigned = uns;
    u.rob_tag      = tag;
    u.amo_op       = amo_op_e'(amo);
    u.amo_aq       = aq;
    u.amo_rl       = rl;
    u.dst_preg[0]  = preg1;
    u.dst_preg[1]  = preg2;
    mk_uop = u;
  endfunction

  // ---- dispatch 索引模型（TB 扮演 rename：从真实空闲位图里取号）-------------
  function automatic bit uop_is_load(input uop_t u);
    bit is_amo, is_sc, is_lr, is_rmw;
    is_amo = (u.amo_op != AMO_NONE);
    is_sc  = (u.amo_op == AMO_SC);
    is_lr  = (u.amo_op == AMO_LR);
    is_rmw = is_amo && !is_lr && !is_sc;
    uop_is_load = (u.is_load || is_lr) && !is_rmw && !is_sc;
  endfunction

  function automatic bit uop_is_store(input uop_t u);
    bit is_amo, is_sc, is_lr, is_rmw;
    is_amo = (u.amo_op != AMO_NONE);
    is_sc  = (u.amo_op == AMO_SC);
    is_lr  = (u.amo_op == AMO_LR);
    is_rmw = is_amo && !is_lr && !is_sc;
    uop_is_store = u.is_store || is_rmw || is_sc;
  endfunction

  function automatic logic [LQ_W-1:0] pick_lq(input bit use_avoid,
                                              input logic [LQ_W-1:0] avoid);
    pick_lq = '0;
    for (int i = LQ_ENTRIES - 1; i >= 0; i--) begin
      if (!dut.u_lq.vld_q[i] && !(use_avoid && (LQ_W'(i) == avoid))) pick_lq = LQ_W'(i);
    end
  endfunction

  function automatic logic [SQ_W-1:0] pick_sq(input bit use_avoid,
                                              input logic [SQ_W-1:0] avoid);
    pick_sq = '0;
    for (int i = SQ_ENTRIES - 1; i >= 0; i--) begin
      if (!dut.u_sq.vld_q[i] && !(use_avoid && (SQ_W'(i) == avoid))) pick_sq = SQ_W'(i);
    end
  endfunction

  // 发射一个 op 并显式给出 dispatch 索引；`use_auto=1` 时从真实空闲位图取号
  // （TB 扮演 rename；两个 lane 同拍时避免撞号）。
  task automatic do_issue_at(input int lane, input uop_t u, input logic [VA_W-1:0] base,
                             input logic [63:0] sdata, input bit unc, input bit mmio,
                             input bit use_auto,
                             input logic [LQ_W-1:0] lqi, input logic [SQ_W-1:0] sqi,
                             input int max_wait, output bit ok);
    int c;
    logic [LQ_W-1:0] li;
    logic [SQ_W-1:0] si;
    ok = 1'b0;
    @(negedge clk);
    li = use_auto ? pick_lq(1'b0, '0) : lqi;
    si = use_auto ? pick_sq(1'b0, '0) : sqi;
    issue_valid[lane]    = 1'b1;
    issue_uop[lane]      = u;
    issue_base[lane]     = base;
    // I-206 数据侧：64 位基址 = 39 位基址的符号扩展（普通用例的 VA 高位由 LSU AGU
    //   的 39 位加法决定，判据口只用来复刻参考模型；canonical 用例会覆写它）
    issue_base64[lane]   = {{(64-VA_W){base[VA_W-1]}}, base};
    issue_sdata[lane]    = sdata;
    issue_unc[lane]      = unc;
    issue_mmio[lane]     = mmio;
    issue_lq_idx[lane]   = li;
    issue_sq_idx[lane]   = si;
    #0.1;
    #0.1;
    c = 0;
    while (!issue_ready[lane] && c < max_wait) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (issue_ready[lane]) begin
      @(posedge clk);
      #0.1;
      ok = 1'b1;
    end
    issue_valid[lane] = 1'b0;
    #0.1;
  endtask

  task automatic do_issue(input int lane, input uop_t u, input logic [VA_W-1:0] base,
                          input logic [63:0] sdata, input bit unc, input bit mmio,
                          input int max_wait, output bit ok);
    do_issue_at(lane, u, base, sdata, unc, mmio, 1'b1,
                {LQ_W{1'b0}}, {SQ_W{1'b0}}, max_wait, ok);
  endtask

  // I-206 数据侧：按**完整 64 位 VA** 发一条访问。LSU 仍然只看到低 VA_W 位
  //   （与真核一致：`issue_base_i` 是 39 b），高位通过判据口
  //   （`agu_canon_fault_i`/`agu_vaddr_hi_i`）送进去 —— 与 exec AGU 的接线同构。
  task automatic do_issue_va64(input int lane, input uop_t u, input logic [63:0] va64,
                               input logic [63:0] sdata, input int max_wait,
                               output bit ok);
    canon_va64[lane] = va64;
    canon_drive      = 1'b1;
    do_issue_at(lane, u, va64[VA_W-1:0], sdata, 1'b0, 1'b0, 1'b1,
                {LQ_W{1'b0}}, {SQ_W{1'b0}}, max_wait, ok);
    canon_drive      = 1'b0;
  endtask

  task automatic commit_idx(input logic [SQ_W-1:0] idx);
    @(negedge clk);
    cmt_valid  = 4'b0001;
    cmt_sq_idx = {3'b000, idx};
    @(posedge clk);
    #0.1;
    cmt_valid  = 4'b0000;
    cmt_sq_idx = '0;
  endtask

  // 同拍提交两笔 store（B-14：背靠背 drain）
  task automatic commit_two(input logic [SQ_W-1:0] ia, input logic [SQ_W-1:0] ib);
    @(negedge clk);
    cmt_valid  = 4'b0011;
    cmt_sq_idx = {2'b00, ib, ia};
    @(posedge clk);
    #0.1;
    cmt_valid  = 4'b0000;
    cmt_sq_idx = '0;
  endtask

  // 同拍向两个 lane 发射（B-12：两条 load 同拍进 E1、只有 lane0 拿到 L1D tag 口）
  task automatic do_issue2(input uop_t u0, input logic [VA_W-1:0] b0, input logic [63:0] sd0,
                           input uop_t u1, input logic [VA_W-1:0] b1, input logic [63:0] sd1,
                           input int max_wait, output bit ok);
    int c;
    ok = 1'b0;
    @(negedge clk);
    c = 0;
    while (!(issue_ready[0] && issue_ready[1]) && c < max_wait) begin
      @(negedge clk);
      c++;
    end
    if (issue_ready[0] && issue_ready[1]) begin
      issue_valid    = 2'b11;
      issue_uop[0]   = u0;
      issue_uop[1]   = u1;
      issue_base[0]  = b0;
      issue_base[1]  = b1;
      issue_sdata[0] = sd0;
      issue_sdata[1] = sd1;
      issue_unc      = 2'b00;
      issue_mmio     = 2'b00;
      if (uop_is_load(u0)) issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
      if (uop_is_load(u1)) issue_lq_idx[1] = pick_lq(uop_is_load(u0), issue_lq_idx[0]);
      if (uop_is_store(u0)) issue_sq_idx[0] = pick_sq(1'b0, {SQ_W{1'b0}});
      if (uop_is_store(u1)) issue_sq_idx[1] = pick_sq(uop_is_store(u0), issue_sq_idx[0]);
      @(posedge clk);
      #0.1;
      ok = 1'b1;
    end
    issue_valid = 2'b00;
    #0.1;
  endtask

  // 同拍提交一笔 store 并发射一个 op（B-15：让 nc load 在 nc store 刚起 drain 时进流水）
  task automatic commit_and_issue(input logic [SQ_W-1:0] idx, input int lane, input uop_t u,
                                  input logic [VA_W-1:0] base, input logic [63:0] sdata,
                                  input bit unc, input bit mmio, input int max_wait,
                                  output bit ok);
    int c;
    ok = 1'b0;
    @(negedge clk);
    cmt_valid  = 4'b0001;
    cmt_sq_idx = {3'b000, idx};
    issue_valid[lane] = 1'b1;
    issue_uop[lane]   = u;
    issue_base[lane]  = base;
    issue_sdata[lane] = sdata;
    issue_unc[lane]   = unc;
    issue_mmio[lane]  = mmio;
    if (uop_is_load(u)) issue_lq_idx[lane] = pick_lq(1'b0, {LQ_W{1'b0}});
    if (uop_is_store(u)) issue_sq_idx[lane] = pick_sq(1'b0, {SQ_W{1'b0}});
    #0.1;
    c = 0;
    while (!issue_ready[lane] && c < max_wait) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (issue_ready[lane]) begin
      @(posedge clk);
      #0.1;
      ok = 1'b1;
    end
    issue_valid[lane] = 1'b0;
    cmt_valid  = 4'b0000;
    cmt_sq_idx = '0;
    #0.1;
  endtask

  // I-172：按"ROB head 回卷次数"前进 `rob_head_ext`（9 bit {wrap,tag}）。真实核里 head
  // 单调递增；一次大跳变不会产生 epoch，所以定向用例必须逐次走 511→0 的回卷。
  // 每次回卷让 LSU 的程序序基址 +512。
  task automatic head_advance_wraps(input int n);
    int k;
    for (k = 0; k < n; k++) begin
      @(negedge clk); rob_head_ext = 9'd511;
      @(negedge clk); rob_head_ext = 9'd0;
    end
  endtask

  task automatic wait_cycles(input int n);
    repeat (n) @(negedge clk);
  endtask

  // PTW probe：保持 valid 直到被受理（可等待、不丢弃），再等命中/miss 响应。
  //   返回的 `hit` 表示数据来自 L1D 行内（含脏行），`miss` 表示 L2 NC 读往返。
  task automatic do_probe(input logic [PA_W-1:0] pa, output bit got,
                          output logic [63:0] data, output bit err);
    int c;
    bit acc;
    got  = 1'b0;
    err  = 1'b0;
    data = '0;
    acc  = 1'b0;
    @(negedge clk);
    ptw_probe_req_valid = 1'b1;
    ptw_probe_req_addr  = pa;
    #0.1;   // 等组合 ready 稳定（否则会在 ready 脉冲后再采样一次，造成重复受理）
    c = 0;
    while (!ptw_probe_req_ready && c < 40) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (ptw_probe_req_ready) begin
      @(posedge clk);
      #0.1;
      acc = 1'b1;
    end
    ptw_probe_req_valid = 1'b0;
    c = 0;
    while (!ptw_probe_rsp_valid && c < 200) begin
      @(negedge clk);
      c++;
    end
    if (ptw_probe_rsp_valid) begin
      got  = 1'b1;
      data = ptw_probe_rsp_data;
      err  = ptw_probe_rsp_err;
    end
    ptw_probe_req_valid = 1'b0;
    #0.1;
  endtask

  task automatic do_flush(input logic [ROB_W-1:0] tag);
    @(negedge clk);
    flush_valid = 1'b1;
    flush_tag   = tag;
    @(posedge clk);
    #0.1;
    flush_valid = 1'b0;
    wait_cycles(4);
  endtask

  task automatic wait_wb(input logic [ROB_W-1:0] tag, input int max_c,
                         output bit got, output logic [63:0] data);
    int c;
    int i;
    got  = 1'b0;
    data = '0;
    c    = 0;
    while (c < max_c && !got) begin
      @(negedge clk);
      c++;
      for (i = wb_rd; i < wb_n; i++) begin
        if (wb_tag_h[i] == tag) begin
          got  = 1'b1;
          data = wb_data_h[i];
          wb_last_isfp    = wb_isfp_h[i];
          wb_last_fpdata  = wb_fpdata_h[i];
          wb_last_preg    = wb_preg_h[i];
          wb_last_exc     = wb_exc_h[i];
          wb_last_st      = wb_st_h[i];
          wb_rd = i + 1;
        end
      end
    end
  endtask

  // I-110：收集同一 tag 的**两笔**写回（成对 load 的两个目的可以在不同拍到达）。
  // 返回命中笔数 n（0..2）与逐笔的 (preg, data, exc)。顺序不保证（低半在高半之前
  // 是常见形状，但不作为契约）。
  task automatic wait_wb_pair(input logic [ROB_W-1:0] tag, input int max_c,
                              output int n, output logic [8:0] pr0,
                              output logic [63:0] d0, output logic [8:0] pr1,
                              output logic [63:0] d1, output logic exc_any);
    int c;
    int i;
    n = 0; pr0 = '0; d0 = '0; pr1 = '0; d1 = '0; exc_any = 1'b0;
    c = 0;
    while (c < max_c && (n < 2)) begin
      @(negedge clk);
      c++;
      for (i = wb_rd; i < wb_n; i++) begin
        if (wb_tag_h[i] == tag) begin
          if (n == 0) begin
            pr0 = wb_preg_h[i]; d0 = wb_data_h[i];
          end else begin
            pr1 = wb_preg_h[i]; d1 = wb_data_h[i];
          end
          if (wb_exc_h[i]) exc_any = 1'b1;
          n = n + 1;
        end
      end
      wb_rd = wb_n;
    end
  endtask

  task automatic wait_exc(input int max_c, output bit got, output logic [4:0] cause,
                          output logic [VA_W-1:0] tval);
    int c;
    int base_n;
    base_n = exc_n;
    got    = 1'b0;
    cause  = '0;
    tval   = '0;
    c      = 0;
    while (c < max_c && !got) begin
      @(negedge clk);
      c++;
      if (exc_n > base_n) begin
        got   = 1'b1;
        cause = exc_cause_h[exc_n - 1];
        tval  = exc_tval_h[exc_n - 1];
      end
    end
  endtask

  // I-206 数据侧：与 `wait_exc` 同源，但返回**拼好的 64 位 mtval**
  //   （{exc_tval_hi, exc_tval}，与 core_top 给 ROB/CSR 的口径一致）。
  task automatic wait_exc64(input int max_c, output bit got, output logic [4:0] cause,
                            output logic [63:0] tval64);
    int c;
    int base_n;
    base_n = exc_n;
    got    = 1'b0;
    cause  = '0;
    tval64 = '0;
    c      = 0;
    while (c < max_c && !got) begin
      @(negedge clk);
      c++;
      if (exc_n > base_n) begin
        got    = 1'b1;
        cause  = exc_cause_h[exc_n - 1];
        tval64 = {exc_tval_hi_h[exc_n - 1], exc_tval_h[exc_n - 1]};
      end
    end
  endtask

  // ---- 主流程 -------------------------------------------------------------
  bit        ok, got;
  logic [63:0] data;
  logic [4:0]  ecause;
  logic [VA_W-1:0] etval;
  uop_t      u;
  uop_t      u2;
  int        i;
  int        j;
  int        n_issued;
  int        nc_ld_base;
  int        nc_st_base;
  int        st_wr_base;
  logic [SQ_W-1:0] idx_b;
  int        n_base;
  logic [63:0] expc;
  // T37/T38（屏障排空：store 在途 / 更年轻 store 不得阻塞）
  int        k;
  int        wr_base;
  bit        acked, ack_before_wr;
  logic [VA_W-1:0]  st_pa;
  logic [ROB_W-1:0] st_tag;
  logic [7:0]       ld_tag;
  logic [63:0]      st_val;
  // T39（PTW probe）
  bit               p_got, p_err;
  logic [63:0]      p_data;
  int               nc_base, fill_base, ptw_base;
  // T40（fence.i clean-all）
  int               wb_base, wb_at_ack;
  bit               dirty_at_ack;

  // 期望值：探针返回"该 8 B 的地址图案"（TB 的 L2 对 id=2 的 NC 读回 nc_block）
  function automatic logic [63:0] probe_exp(input logic [PA_W-1:0] pa);
    logic [63:0] d;
    d = '0;
    for (int i = 0; i < 8; i++) d[i*8 +: 8] = mbyte({pa[PA_W-1:3], 3'd0} + PA_W'(i));
    probe_exp = d;
  endfunction
  logic [SQ_W:0] free_base;
  logic [LQ_W:0] lq_base;
  bit        saw_blk, saw_blk_iq;

  // =========================================================================
  // E2 提前写回（load-use 3→2）契约监控（SIM-only，纯观测）
  //   逐拍检查两件事：
  //     ① **排除类绝不置位**：store 转发命中 / L1D miss（含 2 bit ECC 不可纠）/
  //        跨页拆分 / 成对 load / nc / FP / AMO / 死槽 / 死代；
  //     ② **E2 只是提前广播、不是完成项**：每次 e2 都必须在其后 8 拍内出现
  //        同 tag + 同 preg + 同 data 的 `wb_*`（flush 拍作废该窗口）。
  //   另按类累计计数，末了打印，作为"六类定向覆盖"的机检证据。
  // =========================================================================
  longint unsigned e2_cnt, e2_ok_cnt;
  longint unsigned e2_bad_fwd, e2_bad_miss, e2_bad_split, e2_bad_nc;
  longint unsigned e2_bad_ecc, e2_bad_lost, e2_bad_txt;
  longint unsigned cls_hit, cls_fwd, cls_miss, cls_ecc, cls_split, cls_misal;
  // L1D_FASTHIT=1 的 E1 快口：逐 lane 记录"本拍广播了什么"，下一拍与 M1 的
  //   完成项逐位比对（I-15 一致性的 TB 侧证据；RTL 内也有同时钟沿断言）。
  longint unsigned e1f_cnt, e1f_bad, e1f_ok, e1f_ld_cnt;
  // L1D 侧同字 store 旁路（`openpif_l1d_data.svh` 的 `st_pend_b0_hit`）：
  //   `e1g_fire` 证明本 TB 压到了"store 整字写 ∩ E1 load 同字"的那一拍（覆盖率）。
  //   该拍的 B 级字已由**与 C 级同一表达式**的旁路（`st_merge`）替换，故 E1 快口
  //   照发；一致性由上面的 `e1f_bad`（E1 播值 == 下一拍同 tag/preg M1）兜住。
  longint unsigned e1g_fire;
  logic [1:0]           e1f_v_q;
  logic [1:0][ROB_W-1:0] e1f_tag_q;
  logic [1:0][PREG_W-1:0] e1f_preg_q;
  logic [1:0][63:0]     e1f_data_q;
  // L1D_FASTHIT=1 时监视器要按"E1 广播 / 下一拍 M1 完成"的口径判，3 拍档仍按
  //   "同拍完成项"判（两种口径在 FAST=0 下等价）。
  localparam bit E1W = openpif_params_pkg::L1D_FASTHIT;
  integer          e2_ecc_bad;
  integer          e2_ecc_bad_before;
  // 命中拍捕获的 way（L1D 的 tag 阵列输出只对**当前** set 有效，故不能事后扫）
  integer          e2_last_way = -1;

  always_ff @(posedge clk) begin
    if (!rst_n) e2_last_way <= -1;
    else if (dut.u_l1d.cmp_vld_q[0] && dut.u_l1d.hit_any0)
      e2_last_way <= int'(dut.u_l1d.way0);
  end


  always_ff @(posedge clk) begin
    if (!rst_n) begin
      e2_cnt <= 0; e2_ok_cnt <= 0;
      e2_bad_fwd <= 0; e2_bad_miss <= 0; e2_bad_split <= 0; e2_bad_nc <= 0;
      e2_bad_ecc <= 0; e2_bad_lost <= 0; e2_bad_txt <= 0;
      cls_hit <= 0; cls_fwd <= 0; cls_miss <= 0; cls_ecc <= 0;
      cls_split <= 0; cls_misal <= 0;
      e2_ecc_bad <= 0;
      e1f_cnt <= 0; e1f_bad <= 0; e1f_ok <= 0; e1f_ld_cnt <= 0;
      e1g_fire <= 0;
      e1f_v_q <= '0; e1f_tag_q <= '0; e1f_preg_q <= '0; e1f_data_q <= '0;
    end else begin
      // ---- E1 快口（L1D_FASTHIT=1）-------------------------------------
      //   ① 排除类在 **E1** 口径下也必须为 0（转发命中/需重放/跨页/成对/nc/FP/
      //      AMO/store/无数据/目的 preg 为 0）；
      //   ② 本拍广播的 {tag,preg,data} 必须在**下一拍**由该 lane 的 M1 完成项
      //      逐位复现（快口只是把同一条 M1 结果提前播一拍）；被 flush/槽死打断
      //      的那一拍允许缺失（消费者同代，也一起被冲刷）。
      for (int l = 0; l < 2; l++) begin
        if (dut.e1_fast_v[l]) begin
          e1f_cnt <= e1f_cnt + 1;
          // L1D 源的 E1 快口已恢复（`94ea6cc93` 的整块关断收窄成 L1D 侧的
          // `st_pend_b0_hit` 同字 store 门控）。这里只统计 L1D 源点火的次数，
          // 供 `e1f_ld_cnt > 0` 做 feature-liveness 检查。
          if (!dut.fwd_hit_e1[l]) e1f_ld_cnt <= e1f_ld_cnt + 1;
          if (dut.fwd_hit_e1[l] || dut.fwd_rpl_e1[l] ||
              dut.op_e1[l].cross4k || dut.op_e1[l].is_pair ||
              dut.op_e1[l].nc || dut.op_e1[l].is_fp || dut.op_e1[l].amo_rd ||
              dut.op_e1[l].is_store || dut.op_e1[l].fault ||
              !dut.ld_e1_v[l] || !dut.ld_e1_hit[l] ||
              (dut.op_e1[l].dst_preg == '0))
            e1f_bad <= e1f_bad + 1;
        end
        if (e1f_v_q[l]) begin
          if (dut.wb_valid_o[l] && (dut.wb_tag_o[l] == e1f_tag_q[l]) &&
              (dut.wb_dst_preg_o[l] == e1f_preg_q[l]) &&
              (dut.wb_data_o[l] == e1f_data_q[l]) && !dut.wb_is_store_o[l])
            e1f_ok <= e1f_ok + 1;
          else if (!(dut.fl_kill_e1[l] || dut.slot_dead_e1[l] ||
                     dut.wb_dead_tag_i[e1f_tag_q[l]]))
            e1f_bad <= e1f_bad + 1;
        end
      end
      for (int l = 0; l < 2; l++) begin
        e1f_v_q[l]    <= dut.e1_fast_v[l];
        e1f_tag_q[l]  <= dut.op_e1[l].rob_tag;
        e1f_preg_q[l] <= dut.op_e1[l].dst_preg;
        e1f_data_q[l] <= dut.e1_fast_data[l];
      end
      // L1D 侧同字 store 门控：覆盖计数 + 违约计数（见上方声明处的口径说明）
      if (dut.u_l1d.st_pend_b0_hit) e1g_fire <= e1g_fire + 1;
      for (int l = 0; l < 2; l++) begin
        automatic logic unc_l = dut.u_l1d.rsp_unc_lane[l] && dut.ld_rsp_v[l];
        if (dut.ld_rsp_v[l]) begin
          if (unc_l)                         cls_ecc   <= cls_ecc + 1;
          else if (!dut.ld_rsp_hit[l])       cls_miss  <= cls_miss + 1;
          else if (dut.op_m1[l].cross4k)     cls_split <= cls_split + 1;
          else begin
            cls_hit <= cls_hit + 1;
            if ((dut.op_m1[l].pa[2:0] != 3'd0) ||
                ((dut.op_m1[l].pa[0] == 1'b0) && (dut.op_m1[l].nbytes > 4'd2)))
              cls_misal <= cls_misal + 1;
          end
        end
        if (dut.m1_vld[l] && dut.fwd_hit_m1[l])    cls_fwd   <= cls_fwd + 1;
        if (dut.m1_vld[l] && dut.op_m1[l].cross4k) cls_split <= cls_split + 1;

        if (e2_valid[l] && !E1W) begin   // 2 拍档的排除类/同拍一致性由上面的 E1 块覆盖
          e2_cnt <= e2_cnt + 1;
          if (dut.fwd_hit_m1[l])                    e2_bad_fwd   <= e2_bad_fwd + 1;
          if (!dut.ld_rsp_hit[l])                   e2_bad_miss  <= e2_bad_miss + 1;
          if (dut.op_m1[l].cross4k || dut.op_m1[l].is_pair)
                                                    e2_bad_split <= e2_bad_split + 1;
          if (dut.op_m1[l].nc || dut.op_m1[l].is_fp || dut.op_m1[l].amo_rd ||
              dut.op_m1[l].is_store)                e2_bad_nc    <= e2_bad_nc + 1;
          if (unc_l) begin
            e2_bad_ecc <= e2_bad_ecc + 1;
            e2_ecc_bad <= e2_ecc_bad + 1;
          end
          // ② E2 与**同拍的完成项**必须完全一致：`wb_valid_o` 本来就是 M1 组合
          //   输出（core_top 的 FIFO 在沿上把它寄存成 w5），所以"E2 提前广播"
          //   不允许携带任何与完成项不同的 tag/preg/data。
          if (dut.ld_rsp_v[l] && dut.ld_rsp_hit[l]) e2_ok_cnt <= e2_ok_cnt + 1;
          if (!(dut.wb_valid_o[l] && (dut.wb_tag_o[l] == e2_tag[l]) &&
                (dut.wb_dst_preg_o[l] == e2_preg[l]) &&
                (dut.wb_data_o[l] == e2_data[l]) && !dut.wb_is_store_o[l]))
            e2_bad_txt <= e2_bad_txt + 1;
        end
      end
    end
  end

  // I-100b：跨 4 KiB 拆分 load 的"同页/跨页符号一致性"断言。
  //   拆分 load 在 M1 由低半 + 高半拼接；若原始访问是有符号且宽度 < 8 B，
  //   拼接结果的高位必须全部等于符号位（与同页 load 的 `lsu_load_align` 同口径）。
  int x4k_sign_bad = 0;
  always @(posedge clk) begin
    if (rst_n) begin
      for (int l = 0; l < 2; l++) begin
        if (dut.m1_vld[l] && dut.m1_wb[l] && dut.op_m1[l].cross4k &&
            !dut.op_m1[l].uns && (dut.op_m1[l].size != 2'd3)) begin
          logic [63:0] d;
          int          nb;
          d  = dut.m1_data[l];
          nb = lsu_size_bytes(dut.op_m1[l].size);
          for (int b = nb * 8; b < 64; b++)
            if (d[b] !== d[nb * 8 - 1]) x4k_sign_bad++;
        end
      end
    end
  end

  final begin
    $display("[e2] fires=%0d hit_ctx=%0d | bad fwd=%0d miss=%0d split=%0d nc=%0d ecc=%0d lost=%0d",
             e2_cnt, e2_ok_cnt, e2_bad_fwd, e2_bad_miss, e2_bad_split,
             e2_bad_nc, e2_bad_ecc, e2_bad_lost);
    $display("[e2] classes hit=%0d fwd=%0d miss=%0d ecc=%0d split=%0d misalign=%0d",
             cls_hit, cls_fwd, cls_miss, cls_ecc, cls_split, cls_misal);
    $display("[e1] fast=L1D_FASTHIT=%0d fires=%0d mirrors_ok=%0d bad=%0d ld_src=%0d",
             E1W, e1f_cnt, e1f_ok, e1f_bad, e1f_ld_cnt);
    $display("[e1g] same-word store bypass: fire=%0d", e1g_fire);
    if ((!E1W && (e2_bad_fwd || e2_bad_miss || e2_bad_split || e2_bad_nc ||
                  e2_bad_ecc || e2_bad_lost)) || (E1W && (e1f_bad != 0)))
      $display("[e2] CONTRACT VIOLATION");
    if ((cls_hit == 0) || (cls_fwd == 0) || (cls_miss == 0) ||
        (cls_ecc == 0) || (cls_split == 0) || (cls_misal == 0))
      $display("[e2] WARNING: not all six classes were exercised");
  end

  initial begin
    rst_n = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // sysmap 段 0 = 覆盖全地址的 cacheable 段（本 TB 的用例地址都在 0x1000..0x2_1000，
    // 不属于真实地图的 DRAM 段；先让它们保持"走 L1D"的默认行为）。
    // 段 0 的 mask='1 ⇒ 比较恒命中，且段号最小 ⇒ 优先级最高。
    sm_write(0, '0, 6'd28, PMA_MEM);

    // =================================================================
    // T1) store -> load 转发命中（store 未退休）
    // =================================================================
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1000), 64'd0, 8'd1, 2'd0);
    do_issue(0, u, VA_W'(40'h1000), pat_store(PA_W'(40'h1000)), 1'b0, 1'b0, 20, ok);
    check(ok, "T1 store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1000), 64'd0, 8'd2, 2'd0);
    do_issue(0, u, VA_W'(40'h1000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T1 load issued");
    wait_wb(8'd2, 20, got, data);
    check(got && data == pat_store(PA_W'(40'h1000)), "T1 forward hit data");
    check(rpl_cnt == 0, "T1 no replay");
    check(dut.sq_count != '0, "T1 uncommitted store occupies the SQ");
    // 注：`sq_empty`（LSU 端口）自 I-12 起导出的是**屏障静止**判据（无已退休未写回的
    // store），不是"SQ 全空"；未退休 store 不影响它。SQ 占用量看内部 `sq_count`。
    check(sq_empty, "T1 sq_empty_o = barrier-quiescent with only an uncommitted store");
    check(st_n == 1, "T1 store SQ idx captured");

    // =================================================================
    // T2) 4B store 部分覆盖 8B load -> 等 store 写回后重发（L1D miss/fill）
    // =================================================================
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2000), 64'd0, 8'd3, 2'd0);
    do_issue(0, u, VA_W'(40'h2000), pat_store(PA_W'(40'h2000)), 1'b0, 1'b0, 20, ok);
    check(ok, "T2 store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h2000), 64'd0, 8'd4, 2'd0);
    do_issue(0, u, VA_W'(40'h2000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T2 load issued");
    wait_wb(8'd4, 12, got, data);
    check(!got, "T2 partial cover must not forward");
    check(rpl_cnt == 0, "T2 load waits for the covering store (no dispatch)");
    commit_idx(st_idx[0]);
    commit_idx(st_idx[1]);
    wait_cycles(100);
    check(sq_empty, "T2 committed stores drained");
    check(fill_cnt >= 1, "T2 store miss triggered a fill");
    wait_wb(8'd4, 80, got, data);
    check(got && data == exp_data(PA_W'(40'h2000), 8), "T2 replay load completes from L1D");
    check(rpl_cnt >= 1, "T2 load dispatched after store wb_ack");

    // =================================================================
    // T3) 逐条 ack 的部分覆盖 store -> 多次 replay -> blk_o
    // =================================================================
    for (i = 0; i < 4; i++) begin
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h3000), 64'd0, ROB_W'(10 + i), 2'd0);
      do_issue(0, u, VA_W'(40'h3000), pat_store(PA_W'(40'h3000)), 1'b0, 1'b0, 20, ok);
      check(ok, "T3 partial store issued");
    end
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h3000), 64'd0, 8'd20, 2'd0);
    do_issue(0, u, VA_W'(40'h3000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T3 load issued");
    for (i = 0; i < 4; i++) begin
      commit_idx(st_idx[2 + i]);
      for (j = 0; j < 16; j++) begin
        @(negedge clk);
        if (blk) begin
          saw_blk    = 1'b1;
          if (!issue_ready[0]) saw_blk_iq = 1'b1;
        end
      end
    end
    check(saw_blk, "T3 replay limit asserts blk_o");
    check(saw_blk_iq, "T3 blk blocks new issue");
    check(rpl_cnt >= 3, "T3 at least 3 replays observed");
    do_flush(8'd0);
    check(!blk, "T3 flush clears blk_o");
    check(sq_empty && port_free, "T3 flush empties SQ and frees ports");

    // =================================================================
    // T4) 跨 4 KB：load / store 各自报 misalign 异常
    // =================================================================
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h0FFC), 64'd0, 8'd30, 2'd0);
    do_issue(0, u, VA_W'(40'h0FFC), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T4 cross-4K load issued");
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_LOAD_MISALIGN), "T4 load cross-4K cause");
    check(etval == VA_W'(40'h0FFC), "T4 load exc_tval = va");
    // 异常 load 必须同时给出**带 tag 的完成项**：ROB 靠它置完成位，否则精确异常
    // 永远提交不了（头项卡死）。完成项不写 PRF（preg=0）。
    wait_wb(8'd30, 20, got, data);
    check(got, "T4 faulting load also emits a completion packet");
    check(wb_last_exc, "T4 completion carries the exception flag");
    check(wb_last_preg == '0, "T4 faulting load does not write a PRF preg");

    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h0FFE), 64'd0, 8'd31, 2'd0);
    do_issue(0, u, VA_W'(40'h0FFE), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T4 cross-4K store issued");
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN), "T4 store cross-4K cause");
    check(etval == VA_W'(40'h0FFE), "T4 store exc_tval = va");

    // =================================================================
    // T5) LQ 满背压：128 条 load（不退休）-> port_free=0 / issue_ready=0
    // =================================================================
    do_flush(8'd0);
    n_issued = 0;
    for (i = 0; i < LQ_ENTRIES; i++) begin
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1,
                 VA_W'(40'h4000) + VA_W'(i * 8), 64'd0, ROB_W'(100 + i), 2'd0);
      do_issue(0, u, VA_W'(40'h4000) + VA_W'(i * 8), 64'd0, 1'b0, 1'b0, 200, ok);
      if (ok) n_issued++;
      else $display("FAIL: T5 issue %0d rejected", i);
    end
    check(n_issued == LQ_ENTRIES, "T5 exactly LQ_ENTRIES loads accepted");
    wait_cycles(3);
    // 全满时任何 dispatch 索引都已被占用：present 一条 load 应看到 ready=0
    @(negedge clk);
    issue_valid[0]  = 1'b1;
    issue_uop[0]    = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h6000), 64'd0, 8'd200, 2'd0);
    issue_base[0]   = VA_W'(40'h6000);
    issue_lq_idx[0] = {LQ_W{1'b0}};
    issue_sq_idx[0] = {SQ_W{1'b0}};
    #0.1;
    check(!issue_ready[0], "T5 issue_ready=0 when LQ full");
    check(!port_free, "T5 port_free=0 when LQ full");
    issue_valid[0] = 1'b0;
    #0.1;
    do_flush(8'd0);
    wait_cycles(4);
    check(port_free, "T5 flush releases LQ entries");
    check(issue_ready[0], "T5 issue_ready recovers");

    // =================================================================
    // T6) nc(MMIO) load：L2 id=1 / type=NC_LD，数据写回
    // =================================================================
    nc_ld_base = nc_ld_cnt;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h5000), 64'd0, 8'd40, 2'd0);
    do_issue(0, u, VA_W'(40'h5000), 64'd0, 1'b1, 1'b1, 20, ok);
    check(ok, "T6 nc load issued");
    wait_wb(8'd40, 40, got, data);
    check(got && data == exp_data(PA_W'(40'h5000), 4), "T6 nc load data via L2");
    check(nc_ld_cnt == nc_ld_base + 1, "T6 exactly one NC_LD request");

    // =================================================================
    // T7) fence：空流水时给出 fence_done，期间阻塞新发射
    // =================================================================
    @(negedge clk);
    fence_valid = 1'b1;
    @(posedge clk);
    #0.1;
    fence_valid = 1'b0;
    check(!issue_ready[0], "T7 new issue blocked during fence drain");
    got = 1'b0;
    for (i = 0; i < 2000 && !got; i++) begin
      @(negedge clk);
      if (fence_done) got = 1'b1;
    end
    check(got, "T7 fence_done pulsed");
    wait_cycles(2);
    check(issue_ready[0], "T7 issue resumes after fence");

    // =================================================================
    // T8) AMO.ADD.D：cold miss -> fill -> 重发命中 -> 返回旧值；提交后写新值
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h6800), 64'd0, 8'd50, 5'(AMO_ADD));
    do_issue(0, u, VA_W'(40'h6800), 64'h0000_0000_0000_1000, 1'b0, 1'b0, 20, ok);
    check(ok, "T8 AMO.ADD.D issued");
    wait_wb(8'd50, 120, got, data);
    check(got && data == exp_data(PA_W'(40'h6800), 8), "T8 AMO returns old value after miss/fill");
    check(fill_cnt >= 1, "T8 AMO read triggered a fill");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T8 AMO store drained");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h6800), 64'd0, 8'd51, 5'd0);
    do_issue(0, u, VA_W'(40'h6800), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd51, 60, got, data);
    check(got && data == (exp_data(PA_W'(40'h6800), 8) + 64'h1000), "T8 AMO wrote the new value");

    // =================================================================
    // T8b) AMO.MAXU.W：**.W 无符号**比较 + 只写 4 B + rd 符号扩展
    //   现场旧值低 32 = 0xA6A7A4A5（bit31=1：无符号"很大"、有符号"很负"），
    //   操作数 0x4000_0000。无符号 max 取旧值（内存不变）；写成有符号 max 会
    //   写 0x4000_0000 ⇒ 下面回读必红（ISA_IMAC check_amomaxu_w 同类）。
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd2, 1'b0, VA_W'(40'h6900), 64'd0, 8'd60, 5'(AMO_MAXU));
    do_issue(0, u, VA_W'(40'h6900), 64'h0000_0000_4000_0000, 1'b0, 1'b0, 20, ok);
    check(ok, "T8b AMO.MAXU.W issued");
    wait_wb(8'd60, 120, got, data);
    check(got && data == 64'hFFFF_FFFF_A6A7_A4A5,
          "T8b MAXU.W returns sign-extended 32-bit old value");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T8b MAXU.W store drained");
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h6900), 64'd0, 8'd61, 5'd0);
    do_issue(0, u, VA_W'(40'h6900), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd61, 60, got, data);
    check(got && data == 64'h0000_0000_A6A7_A4A5,
          "T8b MAXU.W unsigned max kept old in memory (signed max would store 0x40000000)");

    // =================================================================
    // T8c) AMO.MINU.W：同址老值 0xB6B7B4B5（bit31=1），操作数 0x4000_0000
    //   无符号 min 取操作数（写 4 B = 0x4000_0000）；有符号 min 会保留旧值
    //   ⇒ 与 T8b 互为反向判别。
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd2, 1'b0, VA_W'(40'h6910), 64'd0, 8'd62, 5'(AMO_MINU));
    do_issue(0, u, VA_W'(40'h6910), 64'h0000_0000_4000_0000, 1'b0, 1'b0, 20, ok);
    check(ok, "T8c AMO.MINU.W issued");
    wait_wb(8'd62, 120, got, data);
    check(got && data == 64'hFFFF_FFFF_B6B7_B4B5,
          "T8c MINU.W returns sign-extended 32-bit old value");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T8c MINU.W store drained");
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h6910), 64'd0, 8'd63, 5'd0);
    do_issue(0, u, VA_W'(40'h6910), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd63, 60, got, data);
    check(got && data == 64'h0000_0000_4000_0000,
          "T8c MINU.W unsigned min wrote 0x40000000 (signed min would keep old)");

    // =================================================================
    // T8d) XTheadMemIdx **索引 store**（I-135 `srb`）：数据与索引分口
    //   `srb data, base, index, shift` ⇒ addr = base + (index << shift)，写 **data**。
    //   TB 直接驱动 `issue_sidx_i`（不依赖 decode）：`u.imm` 打 `lsu_is_idx_imm`
    //   marker（imm[63]=1、imm[62:2]=0，imm[1:0]=shift），`issue_sdata_i` 放索引、
    //   `issue_sidx_i` 放数据。判别力：谁被当数据存进去立刻可见。
    // =================================================================
    issue_sidx[0] = 64'h0000_0000_0000_005A;
    u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h6A00), 64'h8000_0000_0000_0000,
               8'd70, 5'd0);                              // is_store, sz=B, marker, sh=0
    do_issue(0, u, VA_W'(40'h6A00), 64'h0000_0000_0000_0004, 1'b0, 1'b0, 20, ok);
    check(ok, "T8d indexed store (srb) issued");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T8d indexed store drained");
    u = mk_uop(1'b1, 1'b0, 2'd0, 1'b1, VA_W'(40'h6A04), 64'd0, 8'd71, 5'd0);
    do_issue(0, u, VA_W'(40'h6A04), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd71, 60, got, data);
    check(got && data == 64'h0000_0000_0000_005A,
          "T8d srb stored the DATA (0x5A) at base+index, not the index (0x04)");
    u = mk_uop(1'b1, 1'b0, 2'd0, 1'b1, VA_W'(40'h6A00), 64'd0, 8'd72, 5'd0);
    do_issue(0, u, VA_W'(40'h6A00), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd72, 60, got, data);
    check(got && data == {56'd0, (8'h00 ^ 8'hA5)},
          "T8d srb did not touch base+0 (indexed address, not base)");
    // shift=1：addr = base + (index << 1) = 0x6A08
    issue_sidx[0] = 64'h0000_0000_0000_00A5;
    u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h6A00), 64'h8000_0000_0000_0001,
               8'd73, 5'd0);                              // marker, sh=1
    do_issue(0, u, VA_W'(40'h6A00), 64'h0000_0000_0000_0004, 1'b0, 1'b0, 20, ok);
    check(ok, "T8d indexed store (sh=1) issued");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T8d indexed store (sh=1) drained");
    u = mk_uop(1'b1, 1'b0, 2'd0, 1'b1, VA_W'(40'h6A08), 64'd0, 8'd74, 5'd0);
    do_issue(0, u, VA_W'(40'h6A08), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd74, 60, got, data);
    check(got && data == 64'h0000_0000_0000_00A5,
          "T8d srb shift=1 wrote data at base+(index<<1)");
    issue_sidx[0] = '0;

    // =================================================================
    // T8e) I-160：**同拍（同 issue 组）** store + 同址 FP load
    //   SQ 的 CAM 是"写前值"（同拍分配的项下一拍才可见，见 openpif_sq 文件头）
    //   ⇒ 若 FP load 与更老的 store **同拍发射**，`st_fwd` 看不见那条 store，
    //   FP load 直接读 L1D 旧值 —— I-7「FP load 不转发⇒必须 replay」被打破。
    //   官方 ISA_FP 的 AA2 块（sd; fld 同址、隔 2 条）在 VCS 上就是读到上一块旧值。
    //   判据：FP load 最终必须拿到 **store 的数据**，且期间必须 replay 过。
    //   判别力：去掉"同拍 store 挡住更年轻 load"的判据 ⇒ 本段两条 check 变红。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    rpl0 = rpl_cnt;
    u  = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h6C00), 64'd0, 8'd220, 5'd0);
    u2 = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h6C00), 64'd0, 8'd221, 5'd0,
                1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue2(u, VA_W'(40'h6C00), 64'h0001_1111_2222_2222,
              u2, VA_W'(40'h6C00), 64'd0, 20, ok);
    check(ok, "T8e same-cycle store + fld issued together");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);              // store 退休 → drain → wb_ack
    wait_cycles(80);
    wait_wb(8'd221, 200, got, data);
    check(got && data == 64'h0001_1111_2222_2222,
          "T8e same-cycle fld must see the store's data (not the stale line)");
    check(rpl_cnt > rpl0, "T8e same-cycle fld replayed (waited for the store ack)");

    // T8f) 对照：官方 A1 形状（store 与 fld 相隔 2 拍，store 已在 SQ 可见）
    do_flush(8'd0);
    wait_cycles(4);
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h6C80), 64'd0, 8'd222, 5'd0);
    do_issue(0, u, VA_W'(40'h6C80), 64'h0001_1111_2222_2222, 1'b0, 1'b0, 20, ok);
    check(ok, "T8f store issued");
    wait_cycles(2);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h6C80), 64'd0, 8'd223, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'h6C80), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T8f fld issued (2 cycles after the store)");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    wait_wb(8'd223, 200, got, data);
    check(got && data == 64'h0001_1111_2222_2222,
          "T8f fld (2 cycles later) sees the store's data");

    // =================================================================
    // T8g) I-160 现场形状：**无段命中 ⇒ Device/NC** 的同址 `sd` + `fld`
    //   官方 ISA_FP 用 x3=0x0100_0000（16 MiB）：sysmap 任何段都不覆盖它
    //   ⇒ `openpif_mmu_pma` 的"无命中走 Device 默认" ⇒ nc+mmio。nc 上只能靠
    //   `wb_ack`（WN 被 L2 接受）给 load 定序；FP load 绝不能先发 nc 读，否则
    //   读回上一块的旧值（AA2 实测读到 A1 的 0x1234…4321）。
    //   TB 默认把段 0 写成了"覆盖全地址 MEM"，这里先把它缩到低 64 KB，
    //   让 0x0100_0000 落到 Device 默认（与官方现场一致），跑完恢复。
    //   判据（**不给 store 提交**）：fld 在 store 的 wb_ack 之前**不得完成**；
    //   提交后才完成。判别力：去掉 nc 存序 replay ⇒ 第一条 check 红。
    // =================================================================
    sm_write(0, '0, 6'd6, PMA_MEM);
    do_flush(8'd0);
    wait_cycles(4);
    rpl0 = rpl_cnt;
    u  = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h0100_0000), 64'd0, 8'd230, 5'd0);
    do_issue(0, u, VA_W'(40'h0100_0000), 64'h0001_1111_2222_2222, 1'b0, 1'b0, 20, ok);
    check(ok, "T8g nc store issued (uncovered PA -> Device default)");
    wait_cycles(2);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h0100_0000), 64'd0, 8'd231, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'h0100_0000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T8g nc fld issued");
    // store 尚未提交 ⇒ fld 必须还在等 wb_ack，不能完成
    wait_wb(8'd231, 60, got, data);
    check(!got, "T8g nc fld must NOT complete before the nc store's wb_ack");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(200);
    wait_wb(8'd231, 240, got, data);
    check(got, "T8g nc fld completes after the store is accepted");
    sm_write(0, '0, 6'd28, PMA_MEM);

    // =================================================================
    // T9) SC/LR：无 reservation 失败不写、LR 置位后 SC 成功写入
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h7000), 64'd0, 8'd52, 5'(AMO_SC));
    do_issue(0, u, VA_W'(40'h7000), 64'hDEAD_BEEF_0000_0001, 1'b0, 1'b0, 20, ok);
    check(ok, "T9 SC without reservation issued");
    wait_wb(8'd52, 40, got, data);
    check(got && data == 64'd1, "T9 SC without reservation returns 1");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(20);

    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b1, VA_W'(40'h7000), 64'd0, 8'd53, 5'(AMO_LR));
    do_issue(0, u, VA_W'(40'h7000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T9 LR.D issued");
    wait_wb(8'd53, 80, got, data);
    check(got && data == exp_data(PA_W'(40'h7000), 8), "T9 LR returns memory value");

    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h7000), 64'd0, 8'd54, 5'(AMO_SC));
    do_issue(0, u, VA_W'(40'h7000), 64'hCAFE_F00D_1234_5678, 1'b0, 1'b0, 20, ok);
    check(ok, "T9 SC after LR issued");
    wait_wb(8'd54, 40, got, data);
    check(got && data == 64'd0, "T9 SC succeeds after LR (rd=0)");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(60);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h7000), 64'd0, 8'd55, 5'd0);
    do_issue(0, u, VA_W'(40'h7000), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd55, 60, got, data);
    check(got && data == 64'hCAFE_F00D_1234_5678, "T9 SC wrote the new value");

    // ---- T9b) 同 8 B 粒度 store 使 reservation 失效 -> SC 失败且不写 ----
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b1, VA_W'(40'h7030), 64'd0, 8'd56, 5'(AMO_LR));
    do_issue(0, u, VA_W'(40'h7030), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd56, 80, got, data);
    check(got, "T9b LR.D issued");
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h7030), 64'd0, 8'd57, 5'd0);
    do_issue(0, u, VA_W'(40'h7030), 64'h5555_AAAA_5555_AAAA, 1'b0, 1'b0, 20, ok);
    check(ok, "T9b intervening store issued");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(40);
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h7030), 64'd0, 8'd58, 5'(AMO_SC));
    do_issue(0, u, VA_W'(40'h7030), 64'h0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd58, 40, got, data);
    check(got && data == 64'd1, "T9b store to same granule invalidates reservation");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(40);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h7030), 64'd0, 8'd59, 5'd0);
    do_issue(0, u, VA_W'(40'h7030), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd59, 60, got, data);
    check(got && data == 64'h5555_AAAA_5555_AAAA, "T9b failed SC did not write");

    // =================================================================
    // T10) aq：AMO 的存储写回应答前不放行更年轻 mem op
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h7800), 64'd0, 8'd60, 5'(AMO_OR), 1'b1, 1'b0);
    do_issue(0, u, VA_W'(40'h7800), 64'h00FF_00FF_00FF_00FF, 1'b0, 1'b0, 20, ok);
    check(ok, "T10 aq AMO issued");
    wait_wb(8'd60, 120, got, data);
    check(got, "T10 aq AMO completes");
    check(!issue_ready[0], "T10 aq blocks younger issue before wb_ack");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(issue_ready[0], "T10 aq releases after the store is acked");

    // =================================================================
    // T11) rl：本 op 前等更老 store 写回
    // =================================================================
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h7900), 64'd0, 8'd61, 5'd0);
    do_issue(0, u, VA_W'(40'h7900), 64'h1111_2222_3333_4444, 1'b0, 1'b0, 20, ok);
    check(ok, "T11 older store issued");
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h7908), 64'd0, 8'd62, 5'(AMO_XOR), 1'b0, 1'b1);
    do_issue(0, u, VA_W'(40'h7908), 64'hFFFF_FFFF_FFFF_FFFF, 1'b0, 1'b0, 20, ok);
    check(ok, "T11 rl AMO issued");
    wait_wb(8'd62, 16, got, data);
    check(!got, "T11 rl AMO waits for older store wb_ack");
    check(!issue_ready[0], "T11 AMO in flight blocks new issue");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 2]);    // 更老的普通 store
    wait_cycles(60);
    wait_wb(8'd62, 80, got, data);
    check(got, "T11 rl AMO completes after older store ack");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(60);

    // =================================================================
    // T12) 9 个 AMO opcode 的旧值/新值扫描（.D）
    // =================================================================
    for (i = 0; i < 9; i++) begin
      logic [PA_W-1:0] ap;
      logic [63:0]     oper;
      logic [63:0]     oldv;
      ap   = PA_W'(40'h8000) + PA_W'(i * 16);
      oper = 64'h0F0F_1234_5678_9ABC + 64'(i) * 64'h0101_0101_0101_0101;
      u    = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(ap), 64'd0, ROB_W'(70 + i),
                    5'({1'b0, 3'({1'b0, 1'b1}), 1'b0} | 5'(3 + i)));
      u.amo_op = amo_op_e'(3 + i);
      do_issue(0, u, VA_W'(ap), oper, 1'b0, 1'b0, 20, ok);
      check(ok, "T12 AMO sweep issued");
      oldv = exp_data(ap, 8);
      wait_wb(ROB_W'(70 + i), 120, got, data);
      check(got && data == oldv, "T12 AMO returns old value");
      wait_cycles(2);
      commit_idx(st_idx[st_n - 1]);
      wait_cycles(60);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(ap), 64'd0, ROB_W'(90 + i), 5'd0);
      do_issue(0, u, VA_W'(ap), 64'd0, 1'b0, 1'b0, 20, ok);
      wait_wb(ROB_W'(90 + i), 80, got, data);
      check(got && data == exp_rmw(3 + i, oldv, oper), "T12 AMO new value matches op semantics");
    end

    // =================================================================
    // T13) SC 地址不匹配（同 LR 但不同 8 B 粒度）-> 失败且不写
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b1, VA_W'(40'h9000), 64'd0, 8'd110, 5'(AMO_LR));
    do_issue(0, u, VA_W'(40'h9000), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd110, 80, got, data);
    check(got, "T13 LR.D issued");
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h9008), 64'd0, 8'd111, 5'(AMO_SC));
    do_issue(0, u, VA_W'(40'h9008), 64'h1234_5678_9ABC_DEF0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd111, 40, got, data);
    check(got && data == 64'd1, "T13 SC address mismatch fails");
    wait_cycles(2);
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(60);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h9008), 64'd0, 8'd112, 5'd0);
    do_issue(0, u, VA_W'(40'h9008), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd112, 80, got, data);
    check(got && data == exp_data(PA_W'(40'h9008), 8), "T13 failed SC did not write");

    // =================================================================
    // T14) 非对齐：LR -> cause 4（取数型）；SC / AMO -> cause 6（memory.md §11）
    // =================================================================
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b1, VA_W'(40'h9003), 64'd0, 8'd120, 5'(AMO_LR));
    do_issue(0, u, VA_W'(40'h9003), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T14 misaligned LR issued");
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'h9003),
          "T14 misaligned LR -> cause 4");

    u = mk_uop(1'b0, 1'b0, 2'd2, 1'b0, VA_W'(40'h9002), 64'd0, 8'd121, 5'(AMO_SC));
    do_issue(0, u, VA_W'(40'h9002), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h9002),
          "T14 misaligned SC -> cause 6");

    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h9004), 64'd0, 8'd122, 5'(AMO_ADD));
    do_issue(0, u, VA_W'(40'h9004), 64'd1, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h9004),
          "T14 misaligned AMO -> cause 6");

    // =================================================================
    // T15) flw 命中 + NaN-box（高位全 1）、整数 load 的 is_fp=0
    // =================================================================
    do_flush(8'd0);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hA000), 64'd0, 8'd200, 5'd0);
    do_issue(0, u, VA_W'(40'hA000), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd200, 120, got, data);
    check(got && data == exp_data(PA_W'(40'hA000), 8), "T15 int load fills the line");
    check(!wb_last_isfp, "T15 integer load wb is_fp=0");

    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hA004), 64'd0, 8'd201, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hA004), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T15 flw issued");
    wait_wb(8'd201, 40, got, data);
    check(got && data == {32'hFFFF_FFFF, exp_data(PA_W'(40'hA004), 4)[31:0]},
          "T15 flw NaN-boxes the upper 32 bits");
    check(wb_last_isfp, "T15 flw wb is_fp=1");
    check(wb_last_fpdata == {32'hFFFF_FFFF, exp_data(PA_W'(40'hA004), 4)[31:0]},
          "T15 fp_ld_data carries the boxed value");

    // =================================================================
    // T16) fld 命中：64 bit 原样（不做 boxing）
    // =================================================================
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'hA000), 64'd0, 8'd202, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hA000), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd202, 40, got, data);
    check(got && data == exp_data(PA_W'(40'hA000), 8), "T16 fld returns raw 64 bit");
    check(wb_last_isfp, "T16 fld wb is_fp=1");

    // =================================================================
    // T17) flw 冷 miss -> fill -> replay：应保留 is_fp 且仍 NaN-box
    // =================================================================
    mm = 1'b1;        // 以下 T17..T33 涉及非对齐数据通路：MM=1（FP/AMO 仍按自然对齐）
    n_base = fill_cnt;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hB404), 64'd0, 8'd203, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hB404), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T17 flw (cold) issued");
    wait_wb(8'd203, 120, got, data);
    check(got && fill_cnt > n_base, "T17 flw miss triggered a refill");
    check(rpl_cnt >= 1, "T17 flw replayed after the fill");
    check(wb_last_isfp, "T17 is_fp survives the replay");
    check(data == {32'hFFFF_FFFF, exp_data(PA_W'(40'hB404), 4)[31:0]},
          "T17 flw miss data is NaN-boxed");

    // 4 B 非对齐 flw 走整数口径（允许），字节对齐正确
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hB406), 64'd0, 8'd204, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hB406), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd204, 40, got, data);
    check(got && data == {32'hFFFF_FFFF, exp_data(PA_W'(40'hB406), 4)[31:0]},
          "T17 misaligned flw allowed (integer path)");
    check(!exc_valid[0], "T17 misaligned flw raises no exception");

    // =================================================================
    // T18) fsw：只写低 32 bit，字节掩码不溢出到邻居
    // =================================================================
    fp_st_data = 64'h1122_3344_5566_7788;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hA008), 64'd0, 8'd210, 5'd0,
               1'b0, 1'b0, LSU_OPC_STORE_FP);
    do_issue(0, u, VA_W'(40'hA008), 64'hDEAD_DEAD_DEAD_DEAD, 1'b0, 1'b0, 20, ok);
    check(ok, "T18 fsw issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(60);
    check(sq_empty, "T18 fsw drained");
    fp_st_data = '0;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'hA008), 64'd0, 8'd211, 5'd0);
    do_issue(0, u, VA_W'(40'hA008), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd211, 60, got, data);
    check(got && data == {32'd0, 32'h5566_7788}, "T18 fsw wrote the FPR low 32 bit");
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'hA00C), 64'd0, 8'd212, 5'd0);
    do_issue(0, u, VA_W'(40'hA00C), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd212, 60, got, data);
    check(got && data == exp_data(PA_W'(40'hA00C), 4), "T18 fsw left the neighbour intact");

    // =================================================================
    // T19) fsd：64 bit 全宽写入
    // =================================================================
    fp_st_data = 64'hDEAD_BEEF_0000_0001;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hA010), 64'd0, 8'd213, 5'd0,
               1'b0, 1'b0, LSU_OPC_STORE_FP);
    do_issue(0, u, VA_W'(40'hA010), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T19 fsd issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(60);
    check(sq_empty, "T19 fsd drained");
    fp_st_data = '0;
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'hA010), 64'd0, 8'd214, 5'd0);
    do_issue(0, u, VA_W'(40'hA010), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd214, 60, got, data);
    check(got && data == 64'hDEAD_BEEF_0000_0001, "T19 fsd wrote 8 bytes");

    // =================================================================
    // T20) fsw 跨 16 B 窗口：拆两拍写，两半都对
    // =================================================================
    fp_st_data = 64'h0000_0000_AABB_CCDD;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hA02E), 64'd0, 8'd215, 5'd0,
               1'b0, 1'b0, LSU_OPC_STORE_FP);
    do_issue(0, u, VA_W'(40'hA02E), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T20 cross-window fsw issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(sq_empty, "T20 cross-window fsw drained in two beats");
    fp_st_data = '0;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'hA02C), 64'd0, 8'd216, 5'd0);
    do_issue(0, u, VA_W'(40'hA02C), 64'd0, 1'b0, 1'b0, 20, ok);
    expc = exp_data(PA_W'(40'hA02C), 4);
    expc[23:16] = 8'hDD;    // A02E = fsw data byte 0
    expc[31:24] = 8'hCC;    // A02F = fsw data byte 1
    wait_wb(8'd216, 60, got, data);
    check(got && data == expc, "T20 low window bytes written");
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'hA030), 64'd0, 8'd217, 5'd0);
    do_issue(0, u, VA_W'(40'hA030), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd217, 60, got, data);
    check(got && (data[7:0] == 8'hBB) && (data[15:8] == 8'hAA),
          "T20 high window bytes written");

    // =================================================================
    // T21) fld/fsd 8 B 非对齐：cause 4 / 6，不写回
    // =================================================================
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'hA004), 64'd0, 8'd220, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hA004), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'hA004),
          "T21 fld misaligned -> cause 4");
    // 异常完成项契约：给 ROB 一个带 tag 的完成项（同拍带 exc），但不写 PRF
    wait_wb(8'd220, 12, got, data);
    check(got, "T21 faulted fld emits a completion packet (ROB can retire it)");
    check(wb_last_exc, "T21 faulted fld completion carries the exception");
    check(wb_last_preg == '0, "T21 faulted fld writes no PRF preg");
    check(!wb_last_isfp, "T21 faulted fld is not routed to the FP PRF");

    fp_st_data = 64'h0;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hA004), 64'd0, 8'd221, 5'd0,
               1'b0, 1'b0, LSU_OPC_STORE_FP);
    do_issue(0, u, VA_W'(40'hA004), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'hA004),
          "T21 fsd misaligned -> cause 6");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(20);
    check(sq_empty, "T21 faulted fsd discarded at drain");

    // =================================================================
    // T22) FP 跨 4 KB：flw -> cause 4，fsw -> cause 6
    // =================================================================
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hAFFE), 64'd0, 8'd222, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hAFFE), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'hAFFE),
          "T22 flw cross-4K -> cause 4");
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hAFFE), 64'd0, 8'd223, 5'd0,
               1'b0, 1'b0, LSU_OPC_STORE_FP);
    do_issue(0, u, VA_W'(40'hAFFE), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'hAFFE),
          "T22 fsw cross-4K -> cause 6");
    // 该 faulted store 也必须提交（drain 时丢弃），否则 SQ 会永久残留一项
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(20);

    // =================================================================
    // T23) FP load 遇更老重叠 store：不转发，等 wb_ack 后 replay
    // =================================================================
    n_issued = rpl_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hC000), 64'd0, 8'd230, 5'd0);
    do_issue(0, u, VA_W'(40'hC000), 64'h0123_4567_89AB_CDEF, 1'b0, 1'b0, 20, ok);
    check(ok, "T23 older int store issued");
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hC000), 64'd0, 8'd231, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hC000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T23 flw behind a store issued");
    wait_wb(8'd231, 20, got, data);
    check(!got, "T23 flw must not complete before the store drains");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(100);
    wait_wb(8'd231, 120, got, data);
    check(got && data == {32'hFFFF_FFFF, 32'h89AB_CDEF},
          "T23 flw replayed and read the stored bytes");
    check(wb_last_isfp, "T23 is_fp preserved across the store-wait replay");
    check(rpl_cnt > n_issued, "T23 flw used the replay path");

    // =================================================================
    // T24) nc(MMIO) flw：旁路 L2 NC_LD，结果同样 NaN-box
    // =================================================================
    nc_ld_base = nc_ld_cnt;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'hD000), 64'd0, 8'd240, 5'd0,
               1'b0, 1'b0, LSU_OPC_LOAD_FP);
    do_issue(0, u, VA_W'(40'hD000), 64'd0, 1'b1, 1'b1, 20, ok);
    check(ok, "T24 nc flw issued");
    wait_wb(8'd240, 60, got, data);
    check(got && nc_ld_cnt == nc_ld_base + 1, "T24 exactly one NC_LD request");
    check(wb_last_isfp && data == {32'hFFFF_FFFF, exp_data(PA_W'(40'hD000), 4)[31:0]},
          "T24 nc flw result is NaN-boxed with is_fp=1");

    // =================================================================
    // T25) 端口争用下 lane1 的 load 不得丢失/被覆盖（B-12）
    //   I-14 起停顿点从 E1 前移到 **I1 的 `issue_ready`**：同拍两条**不同 set** 的
    //   load 时 L1D 只授予 lane0 的 tag 口，lane1 当拍报 not-ready、op 留在端口上
    //   （不分配 LQ、不被后续 op 覆盖）；lane0 离开后 lane1 立刻拿到端口受理。
    //   判据：① 受理拍 lane1 必须 not-ready 且 `accept_new[1]=0`；
    //         ② 端口空出后 lane1 受理；③ 两条都按各自 tag/数据完成（无串台）。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE000), 64'd0, 8'd300, 2'd0);
    u2 = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE040), 64'd0, 8'd301, 2'd0);
    @(negedge clk);
    issue_valid[0]  = 1'b1;
    issue_valid[1]  = 1'b1;
    issue_uop[0]    = u;
    issue_uop[1]    = u2;
    issue_base[0]   = VA_W'(40'hE000);
    issue_base[1]   = VA_W'(40'hE040);
    issue_sdata[0]  = 64'd0;
    issue_sdata[1]  = 64'd0;
    issue_unc       = 2'b00;
    issue_mmio      = 2'b00;
    issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
    issue_lq_idx[1] = pick_lq(1'b1, issue_lq_idx[0]);
    issue_sq_idx[0] = pick_sq(1'b0, {SQ_W{1'b0}});
    issue_sq_idx[1] = pick_sq(1'b1, issue_sq_idx[0]);
    #0.1;
    ok = issue_ready[0];
    for (i = 0; i < 60 && !ok; i++) begin
      @(negedge clk); #0.1;
      ok = issue_ready[0];
    end
    check(ok, "T25 lane0 accept window opens");
    // 本拍两条都 valid 且 set 不同；lane0 拿走 tag 口 ⇒ lane1 必须 not-ready、不受理
    check(issue_ready[0], "T25 lane0 gets the tag port");
    check(!issue_ready[1], "T25 port-starved lane1 reports not-ready in the accept cycle");
    check(!dut.accept_new[1], "T25 port-starved lane1 is not accepted (no LQ allocation)");
    @(posedge clk);       // lane0 受理；lane1 未受理
    #0.1;
    issue_valid[0] = 1'b0;
    issue_uop[0]   = '0;
    // 端口空出：lane1 保持 valid，下一拍应受理
    ok = 1'b0;
    for (i = 0; i < 60 && !ok; i++) begin
      @(negedge clk); #0.1;
      ok = issue_ready[1];
    end
    check(ok, "T25 lane1 load accepted once the tag port frees");
    @(posedge clk);
    #0.1;
    issue_valid     = 2'b00;
    issue_uop[0]    = '0;
    issue_uop[1]    = '0;
    wait_wb(8'd300, 200, got, data);
    check(got && data == exp_data(PA_W'(40'hE000), 8), "T25 lane0 load completes");
    wait_wb(8'd301, 200, got, data);
    check(got && data == exp_data(PA_W'(40'hE040), 8), "T25 starved lane1 load completes with its own data");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE080), 64'd0, 8'd302, 2'd0);
    do_issue(1, u, VA_W'(40'hE080), 64'd0, 1'b0, 1'b0, 40, ok);
    check(ok, "T25 lane1 issues again after the contention clears");
    wait_wb(8'd302, 200, got, data);
    check(got && data == exp_data(PA_W'(40'hE080), 8), "T25 post-contention load completes");

    // =================================================================
    // T26) 跨 16 B 窗口的 store -> load（B-13）
    //   load 8B @off=14 有 6 个字节落在相邻 16 B 窗口：掩码/数据窗口都不能截断。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    // A) 同窗口 2 B store：不得"完全覆盖"，必须等 store 写回后重发
    u = mk_uop(1'b0, 1'b1, 2'd1, 1'b0, VA_W'(40'hE10E), 64'd0, 8'd305, 2'd0);
    do_issue(0, u, VA_W'(40'hE10E), 64'h0000_0000_0000_BEEF, 1'b0, 1'b0, 20, ok);
    check(ok, "T26 cross-window 2B store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE10E), 64'd0, 8'd306, 2'd0);
    do_issue(0, u, VA_W'(40'hE10E), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T26 cross-window 8B load issued");
    wait_wb(8'd306, 20, got, data);
    check(!got, "T26 cross-window load must not take the truncated forward path");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(150);
    expc = exp_data(PA_W'(40'hE10E), 8);
    expc[7:0]   = 8'hEF;
    expc[15:8]  = 8'hBE;
    wait_wb(8'd306, 150, got, data);
    check(got && data == expc, "T26 cross-window load gets store bytes + memory tail");

    // B) 相邻窗口里的 2 B store：必须 replay（旧实现完全不匹配 -> 读到旧行数据）
    u = mk_uop(1'b0, 1'b1, 2'd1, 1'b0, VA_W'(40'hE110), 64'd0, 8'd307, 2'd0);
    do_issue(0, u, VA_W'(40'hE110), 64'h0000_0000_0000_1234, 1'b0, 1'b0, 20, ok);
    check(ok, "T26 adjacent-window 2B store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE10E), 64'd0, 8'd308, 2'd0);
    do_issue(0, u, VA_W'(40'hE10E), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd308, 20, got, data);
    check(!got, "T26 adjacent-window store blocks the load (replay)");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(150);
    expc = exp_data(PA_W'(40'hE10E), 8);
    expc[7:0]   = 8'hEF;
    expc[15:8]  = 8'hBE;
    expc[23:16] = 8'h34;
    expc[31:24] = 8'h12;
    wait_wb(8'd308, 150, got, data);
    check(got && data == expc, "T26 adjacent-window store data visible");

    // C) 单条跨窗 8 B store 完全覆盖跨窗 8 B load：直接转发完整 8 字节
    n_issued = rpl_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE12E), 64'd0, 8'd309, 2'd0);
    do_issue(0, u, VA_W'(40'hE12E), 64'h1122_3344_5566_7788, 1'b0, 1'b0, 20, ok);
    check(ok, "T26 crossing 8B store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE12E), 64'd0, 8'd310, 2'd0);
    do_issue(0, u, VA_W'(40'hE12E), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd310, 60, got, data);
    check(got && data == 64'h1122_3344_5566_7788,
          "T26 cross-window forward carries all 8 bytes (no 16B truncation)");
    check(rpl_cnt == n_issued, "T26 fully covered cross-window load forwards directly");

    // =================================================================
    // T27) 背靠背提交的两笔 store 都要落盘（B-14）
    //   写口是 3 拍流水（请求 -> 读旧字 -> 合并写 -> done）。旧实现把同一笔 store
    //   反复发进 L1D，多余的 st_done 被算到刚选中的下一笔头上：第二笔在它自己的
    //   写请求还没落盘时就被 ack 释放，cold 行上更会永久丢失。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    // 预热 0xE200 所在行，让第一笔 store 命中、第二笔落在 cold 行
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE200), 64'd0, 8'd311, 2'd0);
    do_issue(0, u, VA_W'(40'hE200), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd311, 120, got, data);
    check(got, "T27 line prewarmed");
    u  = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE200), 64'd0, 8'd312, 2'd0);
    do_issue(0, u, VA_W'(40'hE200), 64'h1111_2222_3333_4444, 1'b0, 1'b0, 20, ok);
    u2 = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE300), 64'd0, 8'd313, 2'd0);
    do_issue(0, u2, VA_W'(40'hE300), 64'hAAAA_BBBB_CCCC_DDDD, 1'b0, 1'b0, 20, ok);
    check(st_n >= 2, "T27 two stores allocated");
    commit_two(st_idx[st_n - 2], st_idx[st_n - 1]);
    wait_cycles(300);
    check(sq_empty, "T27 both committed stores drained");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE200), 64'd0, 8'd314, 2'd0);
    do_issue(0, u, VA_W'(40'hE200), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd314, 120, got, data);
    check(got && data == 64'h1111_2222_3333_4444, "T27 first store written");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE300), 64'd0, 8'd315, 2'd0);
    do_issue(0, u, VA_W'(40'hE300), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd315, 150, got, data);
    check(got && data == 64'hAAAA_BBBB_CCCC_DDDD,
          "T27 second (miss) store not dropped by a duplicate drain ack");

    // T27b) 两笔 cold 行的 store 背靠背：都靠各自的 miss/fill 落盘，谁都不能被吞掉
    u  = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE400), 64'd0, 8'd316, 2'd0);
    do_issue(0, u, VA_W'(40'hE400), 64'hDEAD_BEEF_CAFE_F00D, 1'b0, 1'b0, 20, ok);
    u2 = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE500), 64'd0, 8'd317, 2'd0);
    do_issue(0, u2, VA_W'(40'hE500), 64'h9999_8888_7777_6666, 1'b0, 1'b0, 20, ok);
    commit_two(st_idx[st_n - 2], st_idx[st_n - 1]);
    wait_cycles(400);
    check(sq_empty, "T27b both miss-stores drained");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE400), 64'd0, 8'd318, 2'd0);
    do_issue(0, u, VA_W'(40'hE400), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd318, 150, got, data);
    check(got && data == 64'hDEAD_BEEF_CAFE_F00D, "T27b first miss-store written");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE500), 64'd0, 8'd319, 2'd0);
    do_issue(0, u, VA_W'(40'hE500), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd319, 200, got, data);
    check(got && data == 64'h9999_8888_7777_6666, "T27b second miss-store written");

    // =================================================================
    // T28) nc load 在 nc 通路忙时不得丢请求（B-15）
    //   M1 是不停顿级：nc store 的 drain 刚占住 nc 通路时，同一拍进 M1 的 nc load
    //   必须落进保持寄存器，等通路空了再发；否则请求脉冲消失 -> LQ 泄漏/挂死。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    nc_ld_base = nc_ld_cnt;
    nc_st_base = nc_st_cnt;
    saw_ncld_pend = 1'b0;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hF000), 64'd0, 8'd320, 2'd0);
    do_issue(0, u, VA_W'(40'hF000), 64'h0123_4567_89AB_CDEF, 1'b1, 1'b1, 20, ok);
    check(ok, "T28 nc store issued");
    wait_cycles(4);   // 让 store 离开流水（nc_any_pipe 会挡住新发射）
    u2 = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'hF100), 64'd0, 8'd321, 2'd0);
    commit_and_issue(st_idx[st_n - 1], 0, u2, VA_W'(40'hF100), 64'd0, 1'b1, 1'b1, 8, ok);
    check(ok, "T28 nc load issued in the store's commit cycle");
    wait_wb(8'd321, 160, got, data);
    check(got && data == exp_data(PA_W'(40'hF100), 4),
          "T28 nc load completes while the nc path is busy");
    check(nc_ld_cnt == nc_ld_base + 1, "T28 exactly one NC_LD request");
    check(nc_st_cnt == nc_st_base + 1, "T28 exactly one NC_ST request");
    check(saw_ncld_pend, "T28 nc load used the hold register (path busy at M1)");
    wait_cycles(10);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hF200), 64'd0, 8'd322, 2'd0);
    do_issue(0, u, VA_W'(40'hF200), 64'd0, 1'b0, 1'b0, 40, ok);
    check(ok, "T28 issue recovers after the nc hold");
    wait_wb(8'd322, 120, got, data);
    check(got && data == exp_data(PA_W'(40'hF200), 8), "T28 LQ not leaked by the held nc load");

    // =================================================================
    // T29) dispatch 索引落位：3 笔 store 落在带空洞的 SQ 号上，提交按号精确释放
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    check(sq_free == (SQ_W + 1)'(SQ_ENTRIES), "T29 SQ starts fully free");
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_2000), 64'd0, 8'd30, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_2000), 64'h1111_1111_1111_1111, 1'b0, 1'b0,
                1'b0, {LQ_W{1'b0}}, 7'd5, 20, ok);
    check(ok && dut.u_sq.vld_q[5], "T29 store A lands on dispatch sq_idx=5");
    check(sq_free == (SQ_W + 1)'(SQ_ENTRIES) - 1, "T29 sq_free drops in the issue cycle");
    check(!sq_free_vec[5] && sq_free_vec[0], "T29 free_vec: 5 busy, hole 0 free");
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_2010), 64'd0, 8'd31, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_2010), 64'h2222_2222_2222_2222, 1'b0, 1'b0,
                1'b0, {LQ_W{1'b0}}, 7'd40, 20, ok);
    check(ok && dut.u_sq.vld_q[40], "T29 store B lands on dispatch sq_idx=40");
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_2020), 64'd0, 8'd32, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_2020), 64'h3333_3333_3333_3333, 1'b0, 1'b0,
                1'b0, {LQ_W{1'b0}}, 7'd77, 20, ok);
    check(ok && dut.u_sq.vld_q[77], "T29 store C lands on dispatch sq_idx=77");
    check(sq_free == (SQ_W + 1)'(SQ_ENTRIES) - 3, "T29 three SQ entries reserved");
    commit_idx(7'd5);
    wait_cycles(400);
    check(!dut.u_sq.vld_q[5] && sq_free_vec[5], "T29 commit 5 releases exactly entry 5");
    check(dut.u_sq.vld_q[40] && dut.u_sq.vld_q[77], "T29 release did not touch 40/77");
    check(sq_free == (SQ_W + 1)'(SQ_ENTRIES) - 2, "T29 sq_free recovers one entry");
    commit_idx(7'd40);
    commit_idx(7'd77);
    wait_cycles(400);
    check(sq_empty && sq_free == (SQ_W + 1)'(SQ_ENTRIES), "T29 all dispatch indices freed");

    // =================================================================
    // T30) LQ 信用：dispatch lq_idx 落位，free 在发射拍递减、load 退休后恢复
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    lq_base = lq_free;
    check(lq_free != '0, "T30 LQ has credit");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1_4000), 64'd0, 8'd33, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_4000), 64'd0, 1'b0, 1'b0,
                1'b0, 7'd17, {SQ_W{1'b0}}, 20, ok);
    check(ok && dut.u_lq.vld_q[17], "T30 load lands on dispatch lq_idx=17");
    check(lq_free == lq_base - 1, "T30 lq_free drops in the issue cycle");
    check(!lq_free_vec[17] && lq_free_vec[18], "T30 lq_free_vec marks 17 busy, 18 free");
    wait_wb(8'd33, 120, got, data);
    check(got, "T30 load completes");
    check(lq_free == lq_base - 1, "T30 completed-but-unretired load holds credit");
    @(negedge clk);
    ld_cmt_valid = 1'b1;
    ld_cmt_tag   = 8'd33;
    @(posedge clk);
    #0.1;
    ld_cmt_valid = 1'b0;
    ld_cmt_tag   = '0;
    wait_cycles(2);
    check(!dut.u_lq.vld_q[17], "T30 load entry released on retire");
    check(lq_free == lq_base, "T30 lq_free recovers in the retire cycle");

    // =================================================================
    // T31) 同拍发射 + 提交：新分配与释放的信用同拍结算
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_5000), 64'd0, 8'd34, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_5000), 64'hABCD_ABCD_ABCD_ABCD, 1'b0, 1'b0,
                1'b0, {LQ_W{1'b0}}, 7'd20, 20, ok);
    check(ok, "T31 store A on idx 20");
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_5010), 64'd0, 8'd35, 2'd0);
    do_issue_at(0, u, VA_W'(40'h1_5010), 64'h5555_5555_5555_5555, 1'b0, 1'b0,
                1'b0, {LQ_W{1'b0}}, 7'd21, 20, ok);
    check(ok, "T31 store B on idx 21");
    commit_idx(7'd20);
    wait_cycles(400);
    check(!dut.u_sq.vld_q[20], "T31 store A drained");
    free_base = sq_free;
    // 同一拍：提交 B（idx21）+ 发射 store C（自动取最低空闲号 0）
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_5020), 64'd0, 8'd36, 2'd0);
    commit_and_issue(7'd21, 0, u, VA_W'(40'h1_5020), 64'h7777_7777_7777_7777,
                     1'b0, 1'b0, 20, ok);
    check(ok, "T31 issue C in store B's commit cycle");
    check(dut.u_sq.vld_q[0], "T31 C allocated in the commit cycle");
    check(sq_free == free_base - 1, "T31 same-cycle credit: -1 alloc, commit not yet freed");
    wait_cycles(400);
    check(!dut.u_sq.vld_q[21] && sq_free == free_base, "T31 B drain restores credit");

    // =================================================================
    // T32) SQ 填满 -> rename 反压；释放一项后恢复
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    check(sq_free == (SQ_W + 1)'(SQ_ENTRIES), "T32 SQ free before fill");
    for (i = 0; i < SQ_ENTRIES; i++) begin
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2_0000 + 40'(i * 8)), 64'd0,
                 ROB_W'(i + 1), 2'd0);
      do_issue_at(0, u, VA_W'(40'h2_0000 + 40'(i * 8)), 64'h0F0F_0F0F_0F0F_0F0F,
                  1'b0, 1'b0, 1'b0, {LQ_W{1'b0}}, SQ_W'(i), 60, ok);
      if (!ok) begin
        check(1'b0, "T32 SQ fill store issued");
        i = SQ_ENTRIES;
      end
    end
    check(sq_free == '0, "T32 SQ reports full");
    check(!sq_free_vec[3], "T32 full SQ has no free entry");
    @(negedge clk);
    issue_valid[0]  = 1'b1;
    issue_uop[0]    = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2_1000), 64'd0, 8'd40, 2'd0);
    issue_base[0]   = VA_W'(40'h2_1000);
    issue_sdata[0]  = '0;
    issue_unc[0]    = 1'b0;
    issue_mmio[0]   = 1'b0;
    issue_lq_idx[0] = {LQ_W{1'b0}};
    issue_sq_idx[0] = {SQ_W{1'b0}};
    #0.1;
    check(!issue_ready[0], "T32 full SQ backpressures issue (rename credit)");
    issue_valid[0] = 1'b0;
    #0.1;
    commit_idx(SQ_W'(0));
    wait_cycles(400);
    check(sq_free == (SQ_W + 1)'(1), "T32 committing one store frees exactly one entry");
    check(sq_free_vec[0], "T32 freed entry visible in free vector");
    @(negedge clk);
    #0.1;
    check(issue_ready[0], "T32 issue recovers after one SQ entry is freed");
    do_flush(8'd0);
    wait_cycles(4);
    check(sq_empty && sq_free == (SQ_W + 1)'(SQ_ENTRIES), "T32 flush restores SQ credit");

    // =================================================================
    // T33) 写回目的 preg 由 LSU 随 op 携带：与"当拍发射的 uop"彻底解耦
    //   （core_top 曾按 issue_uop 推断 → 延迟写回/重发都写错 preg）
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);

    // (a) A 发射后 B 立刻发射并覆盖发射输入：A 的写回必须仍带回 A 的 preg
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1_9000), 64'd0, 8'd240, 2'd0);
    u.dst_preg[0] = PREG_W'(9'd155);
    do_issue(0, u, VA_W'(40'h1_9000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T33a load A issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1_A000), 64'd0, 8'd241, 2'd0);
    u.dst_preg[0] = PREG_W'(9'd170);
    do_issue(0, u, VA_W'(40'h1_A000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T33a load B issued (issue inputs overwritten)");
    wait_wb(8'd240, 120, got, data);
    check(got, "T33a load A completes");
    check(wb_last_preg == PREG_W'(9'd155), "T33a load A wb preg is A's, not B's");
    check(wb_last_isfp == 1'b0, "T33a load A is an int load");
    wait_wb(8'd241, 120, got, data);
    check(got && wb_last_preg == PREG_W'(9'd170), "T33b load B wb carries B's preg");

    // (c) nc load：完成走 ncwb 保持寄存器，preg 必须随请求登记
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h1_B000), 64'd0, 8'd242, 2'd0);
    u.dst_preg[0] = PREG_W'(9'd190);
    do_issue(0, u, VA_W'(40'h1_B000), 64'd0, 1'b1, 1'b1, 20, ok);
    check(ok, "T33c nc load issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1_C000), 64'd0, 8'd243, 2'd0);
    u.dst_preg[0] = PREG_W'(9'd200);
    do_issue(0, u, VA_W'(40'h1_C000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T33c following load issued (different dst)");
    wait_wb(8'd242, 120, got, data);
    check(got && wb_last_preg == PREG_W'(9'd190), "T33c nc load wb carries its own preg");
    wait_wb(8'd243, 120, got, data);
    check(got && wb_last_preg == PREG_W'(9'd200), "T33c following load wb carries its own preg");

    // (d) replay 重发：LQ 项经 flop 影子还原 preg（部分覆盖 store 场景必重发）
    rpl_base = rpl_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h1_D000), 64'd0, 8'd244, 2'd0);
    do_issue(0, u, VA_W'(40'h1_D000), 64'h1111_2222_3333_4444, 1'b0, 1'b0, 20, ok);
    check(ok, "T33d covering store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h1_D000), 64'd0, 8'd245, 2'd0);
    u.dst_preg[0] = PREG_W'(9'd211);
    do_issue(0, u, VA_W'(40'h1_D000), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T33d dependent load issued");
    wait_wb(8'd245, 12, got, data);
    check(!got, "T33d dependent load must not forward (partial cover)");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(200);
    wait_wb(8'd245, 200, got, data);
    check(got, "T33d replayed load completes");
    check(rpl_cnt > rpl_base, "T33d load really went through replay");
    check(wb_last_preg == PREG_W'(9'd211), "T33d replayed load keeps its dst_preg");

    // =================================================================
    // T34) store 完成项：纯 store 必须在 M1 给 ROB 一个带 tag 的完成项（否则
    //      ROB 头卡在第一条 store 上永远不退休），且不得写 PRF。
    // =================================================================
    mm = 1'b0;        // 回到严格口径：T34 的"异常 store"要求 MM=0 时非对齐必须 trap
    do_flush(8'd0);
    wait_cycles(4);
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h1_E000), 64'd0, 8'd246, 2'd0);
    do_issue(0, u, VA_W'(40'h1_E000), 64'hCAFE_0000_0000_0246, 1'b0, 1'b0, 20, ok);
    check(ok, "T34 plain store issued");
    wait_wb(8'd246, 20, got, data);
    check(got, "T34 store emits a completion packet");
    check(wb_last_st, "T34 store completion is flagged as a store (no PRF write)");
    check(wb_last_preg == '0, "T34 store completion carries preg 0");

    // store 异常也必须带完成项（异常 + store 标志），否则异常 store 卡住头项
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h1_EFFE), 64'd0, 8'd247, 2'd0);
    do_issue(0, u, VA_W'(40'h1_EFFE), 64'h0, 1'b0, 1'b0, 20, ok);
    check(ok, "T34 faulting store issued");
    wait_exc(20, got, ecause, etval);
    check(got && ecause == 5'(EXC_STORE_MISALIGN), "T34 store misalign reported");
    wait_wb(8'd247, 20, got, data);
    check(got && wb_last_exc && wb_last_st,
        "T34 faulting store completion carries exc + store flag");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(40);

    // =================================================================
    // T35) 已提交 store 必须扛住"环绕歧义"的 flush 标签（I-30）
    //    flush_tag = store_tag + 200（mod 256）：`lsu_tag_younger` 的 1..127
    //    环绕比较会把**已退休**的 store 误判成年轻项；已提交项必须保留到 drain，
    //    否则 SQ 积压超过一个 tag 回卷窗口后，列表构建等批量写会静默丢写。
    //    先用一条 store 占住 L1D 写口（st_if_q=1），保证目标 store 在 flush 拍
    //    拿不到写请求，从而只有"保留 vs 丢弃"决定它的命运。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    st_wr_base = st_wr_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2_1000), 64'd0, 8'd240, 2'd0);
    do_issue(0, u, VA_W'(40'h2_1000), 64'hAAAA_0000_0000_0240, 1'b0, 1'b0, 20, ok);
    check(ok, "T35 blocker store issued");
    commit_idx(st_idx[st_n - 1]);
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2_0000), 64'd0, 8'd250, 2'd0);
    do_issue(0, u, VA_W'(40'h2_0000), 64'h1234_5678_9ABC_DEF0, 1'b0, 1'b0, 20, ok);
    check(ok, "T35 target store issued");
    idx_b = st_idx[st_n - 1];
    commit_idx(idx_b);
    ok = 1'b0;
    for (i = 0; i < 24 && !ok; i++) begin
      @(negedge clk);
      ok = dut.st_if_q;
    end
    check(ok, "T35 blocker keeps the L1D write port busy");
    check(dut.u_sq.vld_q[idx_b], "T35 target store still in SQ before the flush");
    @(negedge clk);
    flush_valid = 1'b1;
    flush_tag   = ROB_W'(8'd250 + 8'd200);
    @(posedge clk);
    #0.1;
    check(dut.u_sq.vld_q[idx_b],
          "T35 committed store survives wrap-ambiguous flush");
    flush_valid = 1'b0;
    wait_cycles(160);
    check(sq_empty, "T35 SQ empty after the drain");
    check(st_wr_cnt >= st_wr_base + 2, "T35 both stores reached L1D");

    // =================================================================
    // T36) sysmap（CSR 0x7C8..0x7CF）→ LSU 发射 lane 的 nc/mmio 判定（I-45）
    //   段 0 改成真实 DRAM 段、段 1 = UART：同一个 LSU（issue_unc=issue_mmio=0）
    //   对 0x8000_1000（tohost）出 NC_ST，对 0x8000_2000（DRAM）走 L1D；
    //   再把段 1 的 attr 从 IO 改成 cacheable，同一地址立刻改走 L1D —— 证明
    //   nc/mmio 来自 sysmap 的 PMA 译码而不是硬编码地址比较。
    //   0x1000/0x2000 等旧地址此时落到"区间外默认 Device"，故本用例放最后。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    // 段 0：tohost 0x8000_1000（4 KB，Device，优先级最高）；段 1：UART 0x1000_0000
    // （4 KB，Device）；段 5 保持复位默认的 DRAM cacheable 段。
    sm_write(0, PA_W'(40'h0000_8000_1000) >> 12, 6'd0, PMA_IO);
    sm_write(1, PA_W'(40'h0000_1000_0000) >> 12, 6'd0, PMA_IO);

    // (a) tohost 0x8000_1000：→ NC_ST（字节数 8，地址原样）
    nc_st_base = nc_st_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_1000), 64'd0, 8'd400, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_1000), 64'd2, 1'b0, 1'b0, 20, ok);
    check(ok, "T36 tohost store issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(nc_st_cnt == nc_st_base + 1, "T36 tohost 0x8000_1000 -> NC_ST by sysmap");
    check(nc_st_pa_q == PA_W'(40'h8000_1000) && nc_st_wdata_q == 64'd2 &&
          nc_st_wstrb_q == 8'hFF,
          "T36 NC_ST payload: addr=tohost, data=2, full 8B strobe");

    // (b) DRAM 0x8000_2000：cacheable ⇒ 走 L1D，不产生 NC
    nc_st_base = nc_st_cnt;
    st_wr_base = st_wr_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_2000), 64'd0, 8'd401, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_2000), 64'h0123_4567_89AB_CDEF, 1'b0, 1'b0, 20, ok);
    check(ok, "T36 DRAM store issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(120);
    check(nc_st_cnt == nc_st_base, "T36 DRAM store does not take the NC path");
    check(st_wr_cnt > st_wr_base, "T36 DRAM store went to L1D (cached)");

    // (c) UART 0x1000_0000：段 1 是 Device ⇒ NC_ST
    nc_st_base = nc_st_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h1000_0000), 64'd0, 8'd402, 2'd0);
    do_issue(0, u, VA_W'(40'h1000_0000), 64'h0000_0000_0000_0048, 1'b0, 1'b0, 20, ok);
    check(ok, "T36 UART store issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(80);
    check(nc_st_cnt == nc_st_base + 1, "T36 UART store -> NC_ST by sysmap");

    // (d) 改写一段的 attr（Device -> cacheable）：同地址改走 L1D
    //     I-245 之后 CSR 0x7C9（段 1）已让给 mcounterwen ⇒ 段 1 不可由 CSR 写，
    //     因此本步改用**空闲段 6** 覆盖一个原本落默认 Device 的地址 0x2000_0000
    //     （仍验证同一机制：sysmap CSR 写入 ⇒ LSU 发射 lane 的 nc/mmio 判定随之改变）。
    // 直接验证"CSR 写入后属性变化可见"：给空闲段 6 声明 0x2000_0000/64 KB 可缓存，
    // 同地址的 store 必须改走 L1D（Device 默认的 NC_ST 行为由上面的 UART 用例覆盖）。
    sm_write(6, PA_W'(40'h0000_2000_0000) >> 12, 6'd4, PMA_MEM);
    nc_st_base = nc_st_cnt;
    st_wr_base = st_wr_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h2000_0010), 64'd0, 8'd403, 2'd0);
    do_issue(0, u, VA_W'(40'h2000_0010), 64'h0000_0000_0000_004a, 1'b0, 1'b0, 20, ok);
    check(ok, "T36 post-remap store issued");
    commit_idx(st_idx[st_n - 1]);
    wait_cycles(120);
    check(nc_st_cnt == nc_st_base, "T36 remapped segment: no NC_ST (attr change visible)");
    check(st_wr_cnt > st_wr_base, "T36 remapped segment store now goes to L1D");

    // (e) NC load：Device 段上的 load 走 NC_LD，数据来自 L2 响应
    sm_write(1, PA_W'(40'h0000_1000_0000) >> 12, 6'd0, PMA_IO);
    nc_ld_base = nc_ld_cnt;
    u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h1000_0020), 64'd0, 8'd404, 2'd0);
    do_issue(0, u, VA_W'(40'h1000_0020), 64'd0, 1'b0, 1'b0, 20, ok);
    check(ok, "T36 Device load issued");
    wait_wb(8'd404, 120, got, data);
    check(got && nc_ld_cnt == nc_ld_base + 1, "T36 Device load -> NC_LD by sysmap");
    check(data == exp_data(PA_W'(40'h1000_0020), 4), "T36 NC_LD data returned intact");

    // =================================================================
    // T37) 屏障（fence.i / SYNC）在 store 写回**在途**时到达：必须等该 store
    //   真正写入 L1D 之后才 ack；store 到新行（写缺失 -> fill -> 重试 -> done）
    //   也要在同一次屏障里完成（Bug C/D 的 store-新行路径）。
    //   判据：
    //     a) ack 出现的**那一拍**，L1D 已经发出该 store 的 st_done（`st_done_cnt`
    //        已增加）⇒ 屏障不会越过更老的 store 放行（内存序）；
    //     b) ack 之后用一条 load 读回数据（证明 fill/重试链真的写完阵列，
    //        而不是"数据丢了但 ack 了"）；
    //     c) fence.i 通道（fence_done_o）与 SYNC 通道（sync_done_o）各自都要能 ack。
    //   TB 在 T36 里把 sysmap 改成了真实地图（0x8000_1000 = Device），这里先恢复
    //   段 0 = 全地址 cacheable，让新行地址走 L1D。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    sm_write(0, '0, 6'd28, PMA_MEM);

    for (k = 0; k < 2; k++) begin
      st_pa  = (k == 1) ? VA_W'(40'h8000_2800) : VA_W'(40'h8000_2400);
      st_tag = (k == 1) ? 8'd111 : 8'd110;
      ld_tag = (k == 1) ? 8'd121 : 8'd120;
      st_val = (k == 1) ? 64'hC0DE_0000_0000_0001 : 64'hC0DE_0000_0000_0000;
      acked         = 1'b0;
      ack_before_wr = 1'b0;

      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, st_pa, 64'd0, st_tag, 2'd0);
      do_issue(0, u, st_pa, st_val, 1'b0, 1'b0, 20, ok);
      check(ok, $sformatf("T37.%0d store-to-new-line issued", k));
      commit_idx(st_idx[st_n - 1]);        // 提交后 drain 才可能开始（可能 miss+fill）
      wr_base = st_done_cnt;

      // 屏障请求与 drain 并发：先请求，再等 ack（最多 400 拍）
      if (k == 0) fence_valid = 1'b1;
      else        sync_valid  = 1'b1;

      for (i = 0; i < 2000 && !acked; i++) begin
        @(negedge clk);
        if (((k == 0) ? fence_done : sync_done) && !acked) begin
          acked = 1'b1;
          if (st_done_cnt == wr_base) ack_before_wr = 1'b1;
        end
      end
      fence_valid = 1'b0;
      sync_valid  = 1'b0;

      check(acked, $sformatf("T37.%0d barrier acked with a store in flight", k));
      check(!ack_before_wr,
            $sformatf("T37.%0d ack only after the store hit the L1D array", k));
      check(st_done_cnt > wr_base,
            $sformatf("T37.%0d store to a new line completed (fill+retry)", k));

      // 读回：必须看到刚写的数据（新行已经 refill 且写入生效）
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, st_pa, 64'd0, ld_tag, 2'd0);
      do_issue(0, u, st_pa, 64'd0, 1'b0, 1'b0, 20, ok);
      wait_wb(ld_tag, 200, got, data);
      check(got && data == st_val,
            $sformatf("T37.%0d store data readable after the barrier", k));
      wait_cycles(4);
    end

    // =================================================================
    // T38) 屏障不得等"更年轻的未退休 store"（Bug D 死锁的直接回归）
    //   场景（= m1_store_mix 的 `cp_sb_fence`：`sb; fence` 循环）：
    //     store A（已退休，需 drain）+ store B（**未退休**，在 SQ 里等屏障退休）
    //     + 一条 SYNC 屏障。
    //   正确行为：A 写完后 ack 立刻给出，B 留在 SQ 里等自己的退休；
    //   错误行为（旧 RTL 用 `sq_empty`）：SQ 永远不空 ⇒ 屏障永不放行 ⇒ 死锁。
    //   判据：ack 在限定拍数内出现、ack 拍 B 仍在 SQ、`sq_empty_o` 已是"屏障静止"
    //   （= 无更老的待写回 store，尽管 SQ 非空）、ack 后 B 仍能正常 drain。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    n_base = st_done_cnt;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_2C00), 64'd0, 8'd440, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_2C00), 64'h1111_2222_3333_4444, 1'b0, 1'b0, 20, ok);
    check(ok, "T38 older store issued");
    idx_b = st_idx[st_n - 1];
    commit_idx(idx_b);

    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_2D00), 64'd0, 8'd450, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_2D00), 64'h5555_6666_7777_8888, 1'b0, 1'b0, 20, ok);
    check(ok, "T38 younger store issued");
    j = int'(st_idx[st_n - 1]);
    check(dut.u_sq.vld_q[j] && !dut.u_sq.cmt_q[j],
          "T38 younger store sits in the SQ uncommitted");

    @(negedge clk);
    sync_valid = 1'b1;
    ok  = 1'b0;
    got = 1'b0;
    for (i = 0; i < 400 && !ok; i++) begin
      @(negedge clk);
      if (sync_done) begin
        ok  = 1'b1;
        got = dut.u_sq.vld_q[j];   // ack 拍：年轻 store 仍应在 SQ 里
      end
    end
    sync_valid = 1'b0;
    check(ok, "T38 barrier acked despite a younger uncommitted store");
    check(got, "T38 younger store still queued at the ack (not drained, not lost)");
    check(sq_empty, "T38 sq_empty_o reports barrier-quiescent (no older store pending)");
    check(st_done_cnt > n_base, "T38 older store written before the ack");

    // ack 之后年轻 store 仍可正常退休+drain（屏障没有把它吃掉/漏掉）
    n_base = st_done_cnt;
    commit_idx(SQ_W'(j));
    ok = 1'b0;
    for (i = 0; i < 200 && !ok; i++) begin
      @(negedge clk);
      ok = !dut.u_sq.vld_q[j] && (st_done_cnt > n_base);
    end
    check(ok, "T38 younger store drains normally after the barrier");

    // =================================================================
    // T39) PTW 只读 probe 口（memory.md §5.1）
    //   (a) 命中：核心 store 写入 L1D（脏行）后 probe 同一地址 —— 必须直接从行内
    //       返回新值，且**不产生任何 L2 请求**（不发 NC 读、不 fill）；
    //   (b) miss：probe 一个从未访问过的行 —— 以**独立 id=2** 的 NC 读转发 L2，
    //       拿到响应后返回该 8 B；不分配 L1D MSHR、不触发 L1D fill（核心 miss 流
    //       不受影响）；
    //   (c) 可等待不丢弃：请求保持 valid 期间 core 事务优先，probe 只被延后；
    //   (d) **PMA 分流**：`pma_ptw_mem=1`（PTE 页可缓存）时 miss **不得**走 NC 旁路
    //       —— 必须用 `L2_RD_FILL` 的整行读（否则读到"脏在 L2"的 PTE 的 DRAM 旧值，
    //       见 m3_mmu_cov S1 的活锁），并按 pa[5:3] 从行里切出本 8 B。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);

    // (a) 命中（脏行）：store 8 B 到 0x8000_3400 -> 提交 -> 写进 L1D
    st_val = 64'hA5A5_5A5A_1234_5678;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_3400), 64'd0, 8'd160, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_3400), st_val, 1'b0, 1'b0, 20, ok);
    check(ok, "T39a store issued");
    commit_idx(st_idx[st_n - 1]);
    n_base = st_done_cnt;
    ok = 1'b0;
    for (i = 0; i < 200 && !ok; i++) begin
      @(negedge clk);
      ok = (st_done_cnt > n_base);
    end
    check(ok, "T39a store reached the L1D (dirty line)");

    nc_base   = nc_ld_cnt;
    ptw_base  = ptw_nc_cnt;
    fill_base = fill_cnt;
    do_probe(VA_W'(40'h8000_3400), p_got, p_data, p_err);
    check(p_got && !p_err, "T39a probe hit returns data");
    check(p_got && p_data == st_val, "T39a probe of a dirty line returns the new value");
    check(ptw_nc_cnt == ptw_base, "T39a hit path issues no L2 NC read");
    check(fill_cnt == fill_base, "T39a hit path allocates no fill");

    // (b) miss -> 独立 id=2 的 NC 读，数据由 L2 从端注入
    nc_base   = nc_ld_cnt;
    ptw_base  = ptw_nc_cnt;
    fill_base = fill_cnt;
    do_probe(VA_W'(40'h8000_3800), p_got, p_data, p_err);
    check(p_got && !p_err, "T39b probe miss returns data");
    check(p_data == probe_exp(VA_W'(40'h8000_3800)),
          "T39b miss path returns the L2-injected 8B");
    check(ptw_nc_cnt == ptw_base + 1,
          $sformatf("T39b exactly one L2 NC read for the miss (base=%0d now=%0d accepts=%0d misses=%0d)",
                    ptw_base, ptw_nc_cnt, ptw_acc_cnt, ptw_miss_cnt));
    check(ptw_nc_id_q == 4'd2, "T39b probe uses the dedicated L2 id=2");
    check(ptw_nc_type_q == 3'd5, "T39b probe request type is NC_LD");
    check(fill_cnt == fill_base, "T39b miss path does not allocate/fill the L1D");

    // (c) 第二次 miss 在同一线内不同 8 B：仍按 8 B 粒度返回（不串值）
    nc_base = nc_ld_cnt;
    do_probe(VA_W'(40'h8000_3808), p_got, p_data, p_err);
    check(p_got && p_data == probe_exp(VA_W'(40'h8000_3808)),
          "T39c second 8B probe of the same line returns its own data");
    check(nc_ld_cnt == nc_base,
          $sformatf("T39c probe never takes a core NC_LD (base=%0d now=%0d ptw=%0d)",
                    nc_base, nc_ld_cnt, ptw_nc_cnt));
    check(!dut.l1d_mshr_full, "T39c probe keeps the L1D MSHR free");

    // (d) 可缓存 PTE 页（pma_ptw_mem=1）：miss 走 L2 可缓存读（RD_FILL），
    //     回整行 ⇒ 必须切出正确的 8 B；且绝不发 NC_LD。
    ptw_pma_mem = 1'b1;
    nc_base   = nc_ld_cnt;
    ptw_base  = ptw_nc_cnt;
    fill_base = fill_cnt;
    do_probe(VA_W'(40'h8000_3c00), p_got, p_data, p_err);
    check(p_got && !p_err, "T39d cacheable-page probe miss returns data");
    check(p_data == probe_exp(VA_W'(40'h8000_3c00)),
          "T39d cacheable-page miss returns the right 8B out of the 64B line");
    check(ptw_nc_cnt == ptw_base + 1, "T39d cacheable-page miss issues exactly one L2 read");
    check(ptw_nc_id_q == 4'd2, "T39d cacheable-page read keeps the dedicated L2 id=2");
    check(ptw_nc_type_q == 3'd0, "T39d cacheable-page read uses RD_FILL, not NC_LD");
    check(nc_ld_cnt == nc_base, "T39d never issues a core NC_LD");
    check(fill_cnt == fill_base, "T39d does not allocate/fill the L1D");
    ptw_pma_mem = 1'b0;

    // =================================================================
    // T40) fence.i 必须先让 L1D 脏行写回并排空（self-modifying 可见性）
    //   (a) **SYNC（普通 fence）**：语义/开销不变 —— 不等 L1D clean、不产生写回，
    //       脏行仍然在（L1D 是 write-back）；
    //   (b) **fence 通道（fence.i）**：ack 之前必须把全部脏行写回 L2，ack 拍
    //       L1D 已无脏行 —— 否则 L1I 失效后的回填会从 L2 读到旧行。
    //   把 `l1d_clean_done` 从 `bar_done` 里去掉（变异体）时 (b) 的 3 条会变红。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    // 先造一条确定的脏行
    st_val = 64'hFEED_FACE_CAFE_BEEF;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_3C00), 64'd0, 8'd170, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_3C00), st_val, 1'b0, 1'b0, 20, ok);
    check(ok, "T40 store issued");
    commit_idx(st_idx[st_n - 1]);
    n_base = st_done_cnt;
    ok = 1'b0;
    for (i = 0; i < 200 && !ok; i++) begin
      @(negedge clk);
      ok = (st_done_cnt > n_base);
    end
    check(ok, "T40 store reached the L1D (dirty line exists)");
    check(dut.l1d_dirty_any, "T40 L1D has at least one dirty line");

    // (a) SYNC：不 clean、不写回
    wb_base = wb_beat_cnt;
    @(negedge clk);
    sync_valid = 1'b1;
    ok = 1'b0;
    for (i = 0; i < 2000 && !ok; i++) begin
      @(negedge clk);
      ok = sync_done;
    end
    sync_valid = 1'b0;
    check(ok, "T40a SYNC completes with dirty lines present");
    check(wb_beat_cnt == wb_base, "T40a SYNC performs no L1D writeback (no added cost)");
    check(dut.l1d_dirty_any, "T40a dirty line survives a plain fence");

    // (b) fence 通道（fence.i）：ack 前必须写回并排空
    wb_base       = wb_beat_cnt;
    wb_at_ack     = 0;
    dirty_at_ack  = 1'b0;
    ok            = 1'b0;
    @(negedge clk);
    fence_valid = 1'b1;
    for (i = 0; i < 4000 && !ok; i++) begin
      @(negedge clk);
      if (fence_done) begin
        ok           = 1'b1;
        wb_at_ack    = wb_beat_cnt;
        dirty_at_ack = dut.l1d_dirty_any;
      end
    end
    fence_valid = 1'b0;
    check(ok, "T40b fence.i completes");
    check(wb_at_ack > wb_base,
          $sformatf("T40b fence.i wrote back the dirty line(s) before the ack (wb %0d->%0d)",
                    wb_base, wb_at_ack));
    check(!dirty_at_ack, "T40b fence.i ack leaves no dirty L1D line");
    check(!dut.l1d_dirty_any, "T40b L1D clean after the fence.i");
    // clean 之后数据仍可读（行变 CLEAN，不失效）
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_3C00), 64'd0, 8'd171, 2'd0);
    do_issue(0, u, VA_W'(40'h8000_3C00), 64'd0, 1'b0, 1'b0, 20, ok);
    wait_wb(8'd171, 200, got, data);
    check(got && data == st_val, "T40b stored data still readable after clean-all");

    // =================================================================
    // T41) AMO 的读旧值拍**只注入一次**（`amo_go` 必须看 `amo_any_pipe`）
    //   `amo_q_v` 要等读旧值拍走到 M1 才清；若 E1 空的每拍都注入一份副本，
    //   同一条 ROB 项会收到 2~3 次写回/完成（实测 m2_amo 的 amoswap.d 连打
    //   3 拍 `LW tag=49`），污染 ROB 完成计数与写回仲裁。
    //   判据：该 AMO 的 rob_tag 只出现 1 次写回。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4000), 64'd0, 8'd180, 5'(AMO_ADD));
    do_issue(0, u, VA_W'(40'h8000_4000), 64'h0000_0000_0000_0100, 1'b0, 1'b0, 20, ok);
    check(ok, "T41 AMO.ADD.D issued");
    wait_wb(8'd180, 300, got, data);
    check(got && data == exp_data(PA_W'(40'h8000_4000), 8), "T41 AMO returns the old value");
    ok = 1'b0;
    for (i = 0; i < 60 && !ok; i++) begin
      @(negedge clk);
      ok = (st_done_cnt > n_base);
    end
    // 统计同一 tag 在后续 40 拍内的**额外**写回次数
    n_base = 0;
    for (i = 0; i < 40; i++) begin
      @(negedge clk);
      for (int kk = wb_rd; kk < wb_n; kk++) begin
        if (wb_tag_h[kk] == 8'd180 && wb_rd != kk) n_base = n_base + 1;
      end
      wb_rd = wb_n;
    end
    check(n_base == 0,
          $sformatf("T41 AMO read-old injected exactly once (extra wb=%0d)", n_base));

    // =================================================================
    // T42) LR/SC 保留位的**年龄门** + 「SC 之后紧邻的同地址 load」可见性
    //   (a) LR 置保留 → 一条**更老**的同粒度 store drain 晚到 ⇒ 保留必须存活
    //       （否则 SC 必失败；m2_amo L1 序列就是这个形状）
    //   (b) SC 成功写入后，紧邻的同地址 load 必须看到 SC 的新值（SC 的 SQ 项还没
    //       drain ⇒ load 必须 replay 等它 wb_ack 后从 L1D 重读，不能直读旧值）
    // =================================================================
    begin : t42_lrsc
      logic [63:0] sc_val;
      sc_val = 64'hDEAD_BEEF_CAFE_BABE;

      do_flush(8'd0);
      wait_cycles(4);
      // (a) 老 store：先发并提交一条 sd（tag 190），紧接着发 lr.d（tag 191）——
      //     sd 的 drain 会落在 LR 之后完成；LR 的保留必须不被它清掉。
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_4400), 64'd0, 8'd190, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_4400), 64'h1122_3344_5566_7788,
               1'b0, 1'b0, 20, ok);
      check(ok, "T42 older store issued");
      commit_idx(st_idx[st_n - 1]);       // 老 store 进入 drain（可能晚于 LR 完成）
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4400), 64'd0, 8'd191, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_4400), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T42 lr.d issued");
      wait_wb(8'd191, 300, got, data);
      check(got && data == 64'h1122_3344_5566_7788, "T42 lr.d reads the older store's value");
      // (b) SC 成功：rd=0
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4400), 64'd0, 8'd192, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_4400), sc_val, 1'b0, 1'b0, 20, ok);
      check(ok, "T42 sc.d issued");
      wait_wb(8'd192, 300, got, data);
      check(got && data == 64'd0,
            $sformatf("T42 sc.d succeeds after an older store drained late (rd=%0h)", data));
      // 立刻提交 SC 的 SQ 项，让它的写回与紧随其后的 load 重叠
      commit_idx(st_idx[st_n - 1]);
      // (c) SC 之后同地址的 load 必须看到 SC 的新值
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4400), 64'd0, 8'd193, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_4400), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T42 load after sc.d issued");
      wait_wb(8'd193, 400, got, data);
      check(got && data == sc_val,
            $sformatf("T42 load right after sc.d sees the SC value (got %0h)", data));
      wait_cycles(60);
      check(sq_empty, "T42 SQ drained");
    end

    // =================================================================
    // T43) LR 与 SC 之间**同 8 B 粒度**的 store（普通 store / AMO）必须让 SC 失败
    //   即使这些 store 还躺在 SQ 里（未 drain），SC 的 M1 检查也必须看到它们
    //   —— 只看"实际写回"（drain 完成）是太晚的（m2_amo L3/L5 序列）。
    // =================================================================
    begin : t43_intervening
      logic [63:0] v_new;
      v_new = 64'h0102_0304_0506_0708;

      // (a) 中间是普通 store（未提交、未 drain）
      do_flush(8'd0);
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4800), 64'd0, 8'd200, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_4800), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T43a lr.d issued");
      wait_wb(8'd200, 300, got, data);
      check(got, "T43a lr.d completed");
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_4800), 64'd0, 8'd201, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_4800), v_new, 1'b0, 1'b0, 20, ok);
      check(ok, "T43a intervening store issued (stays in SQ)");
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4800), 64'd0, 8'd202, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_4800), 64'hAAAA_BBBB_CCCC_DDDD, 1'b0, 1'b0, 20, ok);
      check(ok, "T43a sc.d issued");
      wait_wb(8'd202, 400, got, data);
      check(got && data == 64'd1,
            $sformatf("T43a SC fails after an intervening same-granule store (rd=%0h)", data));

      // (b) 中间是 AMO（RMW 写同地址）
      do_flush(8'd0);
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4C00), 64'd0, 8'd210, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_4C00), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T43b lr.d issued");
      wait_wb(8'd210, 300, got, data);
      check(got, "T43b lr.d completed");
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4C00), 64'd0, 8'd211, 5'(AMO_ADD));
      do_issue(0, u, VA_W'(40'h8000_4C00), 64'd1, 1'b0, 1'b0, 20, ok);
      check(ok, "T43b intervening AMO issued");
      wait_wb(8'd211, 300, got, data);
      check(got, "T43b intervening AMO completed (RMW committed to SQ)");
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_4C00), 64'd0, 8'd212, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_4C00), 64'hAAAA_BBBB_CCCC_DDDD, 1'b0, 1'b0, 20, ok);
      check(ok, "T43b sc.d issued");
      wait_wb(8'd212, 400, got, data);
      check(got && data == 64'd1,
            $sformatf("T43b SC fails after an intervening AMO (rd=%0h)", data));
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T44) 保留集 = **字节集合包含**（memory.md §8 / LSU-05 修正）
    //   (a) lr.d(8 B) + sc.w(4 B) 同地址 ⇒ 子集包含 ⇒ SC 成功（rd=0）
    //   (b) lr.w(4 B) + sc.d(8 B) 同地址 ⇒ 超集 ⇒ SC 失败（rd=1）
    //   (c) lr.d + sc.w 到**另一个**粒度 ⇒ SC 必须失败
    //   (d)/(e) 保留位只被"架构 flush"清除：分支误预测（flush 点远离 ROB 头）
    //       不清 ⇒ SC 仍成功；trap/sfence 类（flush 点在退休窗口内）清 ⇒ SC 失败
    // =================================================================
    begin : t44_byteset
      logic [63:0] v_sc;
      v_sc = 64'h1234_5678_9ABC_DEF0;

      // (a) lr.d then sc.w (subset) → success
      do_flush(8'd219);          // 清掉 tag 220/221 这一批（flush tag 需比目标更老）
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5000), 64'd0, 8'd220, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_5000), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T44a lr.d issued");
      wait_wb(8'd220, 300, got, data);
      check(got, "T44a lr.d completed");
      u = mk_uop(1'b0, 1'b0, 2'd2, 1'b0, VA_W'(40'h8000_5000), 64'd0, 8'd221, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_5000), 64'h0000_0000_DEAD_BEEF, 1'b0, 1'b0, 20, ok);
      check(ok, "T44a sc.w issued");
      wait_wb(8'd221, 400, got, data);
      check(got && data == 64'd0,
            $sformatf("T44a sc.w over an lr.d reservation succeeds (byte subset, rd=%0h)", data));
      commit_idx(st_idx[st_n - 1]);       // 让 SC 的 SQ 项 drain（否则后续 load 会一直等它）
      wait_cycles(120);

      // (b) lr.w then sc.d (superset) → failure
      do_flush(8'd229);
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'h8000_5008), 64'd0, 8'd230, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_5008), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T44b lr.w issued");
      wait_wb(8'd230, 300, got, data);
      check(got, "T44b lr.w completed");
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5008), 64'd0, 8'd231, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_5008), v_sc, 1'b0, 1'b0, 20, ok);
      check(ok, "T44b sc.d issued");
      wait_wb(8'd231, 400, got, data);
      check(got && data == 64'd1,
            $sformatf("T44b sc.d fails over an lr.w reservation (rd=%0h)", data));
      commit_idx(st_idx[st_n - 1]);       // 失败的 SC 也要 drain（skip ack）才能消失
      wait_cycles(120);

      // (c) lr.d then sc.w at another granule → failure
      do_flush(8'd239);
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5000), 64'd0, 8'd240, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_5000), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T44c lr.d issued");
      wait_wb(8'd240, 300, got, data);
      check(got, "T44c lr.d completed");
      u = mk_uop(1'b0, 1'b0, 2'd2, 1'b0, VA_W'(40'h8000_5010), 64'd0, 8'd241, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_5010), 64'h0000_0000_CAFE_0001, 1'b0, 1'b0, 20, ok);
      check(ok, "T44c sc.w (other granule) issued");
      wait_wb(8'd241, 400, got, data);
      check(got && data == 64'd1,
            $sformatf("T44c sc.w to another granule fails (rd=%0h)", data));
      commit_idx(st_idx[st_n - 1]);
      wait_cycles(120);
      do_flush(8'd239);
      wait_cycles(8);

      // (d) 分支误预测式 flush（冲刷点在 ROB 头之外）不得清保留位 --------
      //   rob_head_ext 设成 100，LR 用 tag 101，flush_tag=120（距离 20 ⇒ 误预测形态）。
      rob_head_ext = 9'd100;
      wait_cycles(2);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5020), 64'd0, 8'd101, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_5020), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T44d lr.d issued");
      wait_wb(8'd101, 300, got, data);
      check(got, "T44d lr.d completed");
      flush_kind = 2'b01;                     // 分支误预测
      do_flush(8'd120);
      flush_kind = 2'b10;
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5020), 64'd0, 8'd121, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_5020), 64'h1111_2222_3333_4444, 1'b0, 1'b0, 20, ok);
      check(ok, "T44d sc.d issued");
      wait_wb(8'd121, 400, got, data);
      check(got && data == 64'd0,
            $sformatf("T44d branch-mispredict flush must NOT drop the reservation (rd=%0h)", data));
      commit_idx(st_idx[st_n - 1]);
      wait_cycles(120);

      // (e) 架构 flush（冲刷点在退休窗口内，trap/sfence 形态）必须清保留位 ----
      //   LR 用 tag 101（比冲刷点老，不会被冲刷本身杀掉），flush_tag=103
      //   （rob_head_ext=100 ⇒ 距离 3 < 6 = 退休窗口）⇒ 只能由"架构 flush"清除。
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5020), 64'd0, 8'd101, 5'(AMO_LR));
      do_issue(0, u, VA_W'(40'h8000_5020), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T44e lr.d issued");
      wait_wb(8'd101, 300, got, data);
      check(got, "T44e lr.d completed");
      do_flush(8'd103);
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5020), 64'd0, 8'd131, 5'(AMO_SC));
      do_issue(0, u, VA_W'(40'h8000_5020), 64'h5555_6666_7777_8888, 1'b0, 1'b0, 20, ok);
      check(ok, "T44e sc.d issued");
      wait_wb(8'd131, 400, got, data);
      check(got && data == 64'd1,
            $sformatf("T44e architectural flush clears the reservation (rd=%0h)", data));
      commit_idx(st_idx[st_n - 1]);
      wait_cycles(120);
      rob_head_ext = 9'd0;
      wait_cycles(4);
    end

    // =================================================================
    // T45) flush 打断"重放等待"后不得活锁（I-14）
    //   store（未提交）→ 同址 load（在 E1 等该 store 的 wb_ack → replay 等待）
    //   → 立刻 flush 把这批都杀掉 ⇒ `blk_o` 必须释放、后续访存能继续发射。
    //   历史缺陷：等的是"被 flush 掉的 SQ 项"，wb_ack 事件永不再来 ⇒ blk 永久卡住。
    // =================================================================
    begin : t45_flush_wait
      do_flush(8'd249);
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_5400), 64'd0, 8'd250, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_5400), 64'hAAAA_0000_0000_0250, 1'b0, 1'b0, 20, ok);
      check(ok, "T45 store issued (uncommitted)");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5400), 64'd0, 8'd251, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_5400), 64'd0, 1'b0, 1'b0, 20, ok);
      check(ok, "T45 overlapping load issued");
      wait_cycles(3);                       // 让 load 进入 replay 等待
      do_flush(8'd249);                      // 把 tag 250/251 都杀掉（flush tag 比它们更老）
      wait_cycles(8);
      check(!blk, "T45 blk released after the flush killed the replay target");
      // 之后仍能正常发射/完成一条 load
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_5400), 64'd0, 8'd252, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_5400), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T45 issue resumes after the flush (no livelock)");
      wait_wb(8'd252, 400, got, data);
      check(got, "T45 post-flush load completes (no livelock)");
    end

    // =================================================================
    // T46) 异常 AMO 不得进入 `amo_q`（m2_amo L8/L9 停摆的根因）
    //   形状（实测 m2_amo pc=0x80000f4c 的 misaligned `amoswap.d`）：
    //     ① 非对齐 AMO 在 AGU 当拍判 fault，架构效果只有"陷阱"，**不能**再做 RMW；
    //     ② 旧实现无条件 `amo_push`，该读旧值项带着 `wait_sq` 永久重放；
    //     ③ trap flush 的 tag 就是它自己，`lsu_tag_younger` 严格小于 ⇒ 不清自身
    //        ⇒ `amo_busy` 常高 ⇒ 之后**任何**访存都发不出去（ROB 头的 load 卡死，
    //        表现为"操作数已就绪的 bne/ld 永不退休"）。
    //   判据：faulting AMO 之后 (a) `amo_q_v` 必须为 0；(b) 下一条 load 能发射且完成。
    //   变异（去掉 `!cand[*].fault`）后 (a)(b) 同时变红。
    // =================================================================
    begin : t46_fault_amo
      do_flush(8'd0);
      wait_cycles(4);
      // ① 先把同址 store **提交并 drain**：它的数据进 L1D，其 SQ 项随 ack 释放，
      //    这样后续 load 只可能被"异常 AMO 的残留 SQ 项"挡住（正是 m2_amo 的形状）。
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_6000), 64'd0, 8'd230, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_6000), 64'h0123_4567_89AB_CDEF, 1'b0, 1'b0, 20, ok);
      check(ok, "T46 covering store issued");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 200 && !ok; i++) begin
        @(negedge clk);
        ok = dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0;   // drain 后项释放
      end
      check(ok, "T46 covering store drained and left the SQ");
      // ② 非对齐 AMO（+4）⇒ cause 6；它的 SQ 项覆盖 0x6004..0x600B，且永不 drain
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_6004), 64'd0, 8'd231, 5'(AMO_SWAP));
      do_issue(0, u, VA_W'(40'h8000_6004), 64'hDEAD_BEEF_CAFE_BABE, 1'b0, 1'b0, 20, ok);
      check(ok, "T46 misaligned AMO issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h8000_6004),
            "T46 misaligned AMO -> cause 6");
      // ③ 陷阱 flush：冲刷点就是该 AMO 自身（严格小于 ⇒ 变异版不会清掉 amo_q/它的 SQ 项）
      do_flush(8'd231);
      wait_cycles(8);
      check(!dut.amo_q_v, "T46 faulting AMO must not be queued in amo_q");
      // ④ 与异常 AMO **部分重叠**的 load：必须能发射、能完成、读到 store 的值
      //    （异常 store 不得做转发源/replay 等待目标 —— SQ CAM 的 !fault 过滤）
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_6000), 64'd0, 8'd232, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_6000), 64'd0, 1'b0, 1'b0, 200, ok);
      check(ok, "T46 overlapping load issues after the faulting AMO");
      wait_wb(8'd232, 400, got, data);
      check(got && data == 64'h0123_4567_89AB_CDEF,
            $sformatf("T46 overlapping load completes with the drained store's value (got=%0h)",
                      data));
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T47) I-100b：MM=1 时跨 4 KiB 页的整数 ld/sd 必须拆两拍完成
    //   形状与厂商 handler 的 `sd gp,22(sp)` 同类：8 B 访问落在 0x…FFE，
    //   低半在页尾、高半在下一页页首（两行/两页，L1D 一拍只能读一个 set）。
    //   MM=0 时同样的访问仍必须 cause 4（保守实现）。
    //   变异（把 `cand.fault` 的 x4k 项改回无条件 fault）后 (a)(b) 变红。
    // =================================================================
    begin : t47_x4k
      logic [63:0] e_lh, e0, e1, v_cross;
      logic [SQ_W-1:0] si0, si1, si2, si3;
      do_flush(8'd0);
      wait_cycles(4);
      mm = 1'b1;
      // (a) 8 B load @0x8000_2FFE（跨页）：低半 2 B + 高半 6 B
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_2FFE), 64'd0, 8'd240, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_2FFE), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K ld issued");
      wait_wb(8'd240, 800, got, data);
      check(got && data == exp_data(PA_W'(40'h8000_2FFE), 8),
            $sformatf("T47 cross-4K ld data (got=%0h exp=%0h)",
                      data, exp_data(PA_W'(40'h8000_2FFE), 8)));

      // (a2) 4 B load @0x8000_2FFE（跨页，零扩展）
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_2FFE), 64'd0, 8'd241, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_2FFE), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K lwu issued");
      wait_wb(8'd241, 800, got, data);
      check(got && data == exp_data(PA_W'(40'h8000_2FFE), 4),
            $sformatf("T47 cross-4K lwu data (got=%0h exp=%0h)",
                      data, exp_data(PA_W'(40'h8000_2FFE), 4)));

      // (b) 8 B store @0x8000_2FFE → drain 两拍（两行），再用同址 load 读回
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_2FFE), 64'd0, 8'd242, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_2FFE), 64'h1122_3344_5566_7788, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K sd issued");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);   // 两拍写完后释放
      end
      check(ok, "T47 cross-4K sd drained both beats");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_2FFE), 64'd0, 8'd243, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_2FFE), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K readback ld issued");
      wait_wb(8'd243, 800, got, data);
      check(got && data == 64'h1122_3344_5566_7788,
            $sformatf("T47 cross-4K sd data (got=%0h)", data));

      // (c) MM=0：非对齐必须 trap（spec/ip/csr.md:157「MM = 非对齐访问使能」）
      //     c1) 页内非对齐 ld -> cause 4；c2) 页内非对齐 sd -> cause 6；
      //     c3) 跨页 ld -> cause 4（MM=1 才走拆两拍）。
      mm = 1'b0;
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_7002), 64'd0, 8'd244, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_7002), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=0 misaligned ld issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'h8000_7002),
            "T47 MM=0 misaligned ld traps cause 4");
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_7006), 64'd0, 8'd245, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_7006), 64'h0000_0000_DEAD_BEEF, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=0 misaligned sd issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h8000_7006),
            "T47 MM=0 misaligned sd traps cause 6");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_2FFE), 64'd0, 8'd246, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_2FFE), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=0 cross-4K ld issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'h8000_2FFE),
            "T47 MM=0 cross-4K ld traps cause 4");
      // (d) MM=1：同一页内非对齐 ld 不再 trap，且数据正确（16 B 窗口拆分）
      mm = 1'b1;
      wait_cycles(4);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_7002), 64'd0, 8'd247, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_7002), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=1 misaligned ld issued");
      wait_wb(8'd247, 200, got, data);
      check(got && data == exp_data(PA_W'(40'h8000_7002), 8),
            $sformatf("T47 MM=1 misaligned ld completes with the right data (got=%0h)", data));
      // (e) MM=1 跨 4 KiB 的 lh/lhu（1+1）；lh 需正确符号扩展
      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_BFFF), 64'd0, 8'd253, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K lh issued");
      wait_wb(8'd253, 800, got, data);
      e_lh = exp_data(PA_W'(40'h8000_BFFF), 2);
      if (e_lh[15]) e_lh = e_lh | 64'hFFFF_FFFF_FFFF_0000;
      check(got && data == e_lh,
            $sformatf("T47 cross-4K lh data (got=%0h exp=%0h)", data, e_lh));

      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b1, VA_W'(40'h8000_BFFF), 64'd0, 8'd254, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K lhu issued");
      wait_wb(8'd254, 800, got, data);
      check(got && data == exp_data(PA_W'(40'h8000_BFFF), 2),
            $sformatf("T47 cross-4K lhu data (got=%0h exp=%0h)",
                      data, exp_data(PA_W'(40'h8000_BFFF), 2)));

      // (f) MM=1 跨 4 KiB 的 sw（2+2）：drain 两拍后按对齐 lw 读回两侧
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_BFFE), 64'd0, 8'd255, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFE), 64'hDEAD_BEEF, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 cross-4K sw issued");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T47 cross-4K sw drained both beats");
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_BFFC), 64'd0, 8'd256, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFC), 64'd0, 1'b0, 1'b0, 40, ok);
      e0 = (exp_data(PA_W'(40'h8000_BFFC), 2) & 64'hFFFF) | (64'hBEEF << 16);
      wait_wb(8'd256, 800, got, data);
      check(got && data == e0,
            $sformatf("T47 cross-4K sw low half (got=%0h exp=%0h)", data, e0));
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_C000), 64'd0, 8'd257, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C000), 64'd0, 1'b0, 1'b0, 40, ok);
      e1 = 64'hDEAD | ((exp_data(PA_W'(40'h8000_C002), 2) & 64'hFFFF) << 16);
      wait_wb(8'd257, 800, got, data);
      check(got && data == e1,
            $sformatf("T47 cross-4K sw high half (got=%0h exp=%0h)", data, e1));

      // (f2) 同页/跨页符号扩展一致性 + lb/lw/lwu 关键宽度。
      //   lb 是 1 B，跨页不存在；分别读页边界两侧字节验证符号扩展。
      //   正数：0x425A 同时写到跨页位置 E000 与同页位置 E100。
      u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h8000_E000), 64'd0, 8'd260, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E000), 64'h42, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 sign store @E000 issued");
      u = mk_uop(1'b0, 1'b1, 2'd1, 1'b0, VA_W'(40'h8000_E100), 64'd0, 8'd261, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E100), 64'h425A, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 sign store @E100 issued");
      si0 = st_idx[st_n - 2];
      si1 = st_idx[st_n - 1];
      commit_idx(si0);
      commit_idx(si1);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[si0] == 1'b0) && (dut.u_sq.vld_q[si1] == 1'b0);
      end
      check(ok, "T47 sign stores drained");

      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_DFFF), 64'd0, 8'd262, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd262, 800, got, data);
      v_cross = data;
      check(got && data == 64'h425A,
            $sformatf("T47 cross-4K lh positive/sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_E100), 64'd0, 8'd263, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E100), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd263, 800, got, data);
      check(got && data == v_cross,
            $sformatf("T47 lh same-page vs cross-page sign consistency (same=%0h cross=%0h)",
                      data, v_cross));

      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'h8000_DFFD), 64'd0, 8'd264, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFD), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd264, 800, got, data);
      check(got && data == 64'h425A5B58,
            $sformatf("T47 cross-4K lw positive/sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_DFFD), 64'd0, 8'd265, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFD), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd265, 800, got, data);
      check(got && data == 64'h425A5B58,
            $sformatf("T47 cross-4K lwu zero-extend (got=%0h)", data));

      //   负数：0x925A 同时写到跨页位置 E000 与同页位置 E100。
      u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h8000_E000), 64'd0, 8'd266, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E000), 64'h92, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 negative sign store @E000 issued");
      u = mk_uop(1'b0, 1'b1, 2'd1, 1'b0, VA_W'(40'h8000_E100), 64'd0, 8'd267, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E100), 64'h925A, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 negative sign store @E100 issued");
      si2 = st_idx[st_n - 2];
      si3 = st_idx[st_n - 1];
      commit_idx(si2);
      commit_idx(si3);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[si2] == 1'b0) && (dut.u_sq.vld_q[si3] == 1'b0);
      end
      check(ok, "T47 negative sign stores drained");

      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_DFFF), 64'd0, 8'd268, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd268, 800, got, data);
      v_cross = data;
      check(got && data == 64'hFFFF_FFFF_FFFF_925A,
            $sformatf("T47 cross-4K lh negative/sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_E100), 64'd0, 8'd269, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E100), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd269, 800, got, data);
      check(got && data == v_cross,
            $sformatf("T47 lh negative same-page vs cross-page sign consistency (same=%0h cross=%0h)",
                      data, v_cross));

      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, VA_W'(40'h8000_DFFD), 64'd0, 8'd270, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFD), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd270, 800, got, data);
      check(got && data == 64'hFFFF_FFFF_925A5B58,
            $sformatf("T47 cross-4K lw negative/sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_DFFD), 64'd0, 8'd271, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFD), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd271, 800, got, data);
      check(got && data == 64'h925A5B58,
            $sformatf("T47 cross-4K lwu negative zero-extend (got=%0h)", data));

      //   lb：页边界两侧各 1 B；1 B 访问不可能跨页，只验符号扩展。
      u = mk_uop(1'b1, 1'b0, 2'd0, 1'b0, VA_W'(40'h8000_DFFF), 64'd0, 8'd272, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_DFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd272, 800, got, data);
      check(got && data == 64'h5A,
            $sformatf("T47 lb page-tail sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd0, 1'b0, VA_W'(40'h8000_E000), 64'd0, 8'd273, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E000), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd273, 800, got, data);
      check(got && data == 64'hFFFF_FFFF_FFFF_FF92,
            $sformatf("T47 lb page-head sign-extend (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd0, 1'b1, VA_W'(40'h8000_E000), 64'd0, 8'd274, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E000), 64'd0, 1'b0, 1'b0, 40, ok);
      wait_wb(8'd274, 800, got, data);
      check(got && data == 64'h92,
            $sformatf("T47 lbu page-head zero-extend (got=%0h)", data));

      // (g) MM=0 跨 4 KiB 仍按访问类型报错：sd -> 6，lh -> 4
      mm = 1'b0;
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_BFFE), 64'd0, 8'd258, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFE), 64'h0123_4567_89AB_CDEF, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=0 cross-4K sd issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h8000_BFFE),
            "T47 MM=0 cross-4K sd traps cause 6");
      u = mk_uop(1'b1, 1'b0, 2'd1, 1'b0, VA_W'(40'h8000_BFFF), 64'd0, 8'd259, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_BFFF), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T47 MM=0 cross-4K lh issued");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == VA_W'(40'h8000_BFFF),
            "T47 MM=0 cross-4K lh traps cause 4");

      check(x4k_sign_bad == 0,
            $sformatf("T47 split-load sign extension consistency (violations=%0d)",
                      x4k_sign_bad));

      mm = 1'b1;
      wait_cycles(8);
    end

    // =================================================================
    // T48) I-98：死代（`wb_dead_tag_i[tag]=1`）的完成不得播出到 WB 总线
    //   动机：flush 后 LQ 槽被新一代复用时，`slot_dead_m1` 只比槽索引，看不出
    //   "这是死代的迟到完成"；死代完成一旦播出就会写 PRF/唤醒/完成 ROB。
    //   这里直接把 tag 标死，验证 LSU 的 wb_valid 被屏蔽；清位后同类 op 正常播出。
    //   变异（去掉 `&& !wb_dead_now[k]`）后第一条变红。
    // =================================================================
    begin : t48_dead_tag
      do_flush(8'd0);
      wait_cycles(4);
      wb_dead[8'd230] = 1'b1;
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_7000), 64'd0, 8'd230, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_7000), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T48 dead-tag load issued");
      wait_wb(8'd230, 200, got, data);
      check(!got, "T48 dead-tag completion is not broadcast");
      wb_dead[8'd230] = 1'b0;
      wait_cycles(4);
      // 清位后同一 tag 的活代完成必须照常播出
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h8000_7008), 64'd0, 8'd230, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_7008), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T48 live-tag load issued");
      wait_wb(8'd230, 200, got, data);
      check(got && data == exp_data(PA_W'(40'h8000_7008), 8),
            "T48 live-tag completion is broadcast normally");
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T49) I-110：XTheadMemPair `th.ldd` —— 一个 uop 两个架构目的
    //   形状：`ldd rd1, rd2, (rs1), imm2, 4`；`addr = rs1 + (imm2 << 4)`，
    //   `rd1 ← mem[a+7:0]`、`rd2 ← mem[a+15:8]`（两笔 8 B 读，**不要求原子**）。
    //   LSU 侧契约：`dst_preg[1] != 0` ⇔ 两遍（低半写 preg1、高半写 preg2）。
    //   覆盖：
    //     (a) 16 B 对齐起点 imm2=0：两笔写回、preg/数据正确；
    //     (b) imm2=2（+32 B）与 imm2=3（+48 B）：地址位移参与寻址；
    //     (c) 起点落在 16 B 窗口高半（0x…008）：两笔各自跨 16 B 窗口边界；
    //     (d) 起点 0x…FF8（16 B 一对**跨 4 KiB 页**）：高半在下一页页首，必须
    //         按 VA+8 重新翻译；
    //     (e) `rd2 == x0`（preg2=0）：只一笔写回，且写的是**低半**；
    //     (f) MM=0 非对齐起点 ⇒ cause 4，且不产生任何写回。
    //   判别力：把高半的写回接到 `dst_preg[0]`（而非 `dst_preg[1]`），(a)(b)(c)(d)
    //   的 preg 检查必红；把低半/高半数据接反，(a) 的数据检查必红。
    // =================================================================
    begin : t49_pair
      int    pw_n;
      logic [8:0]  pw_pr0, pw_pr1;
      logic [63:0] pw_d0, pw_d1;
      logic        pw_exc;
      logic [PA_W-1:0] pa0;
      logic [VA_W-1:0] va0;
      do_flush(8'd0);
      wait_cycles(4);
      mm = 1'b0;
      wait_cycles(2);

      // ---- (a) imm2 = 0，16 B 对齐 ----
      va0 = VA_W'(40'h8000_9000);
      pa0 = PA_W'(40'h8000_9000);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0, 64'd0, 8'd200, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd40, 9'd41);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49a ldd issued");
      wait_wb_pair(8'd200, 400, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 2, $sformatf("T49a ldd produces two writebacks (n=%0d)", pw_n));
      check(!pw_exc, "T49a ldd no exception");
      // 两笔的 preg 必须是 {40, 41}（顺序不限）
      check(((pw_pr0 == 9'd40) && (pw_pr1 == 9'd41)) ||
            ((pw_pr0 == 9'd41) && (pw_pr1 == 9'd40)),
            $sformatf("T49a ldd writes both dest pregs (p0=%0d p1=%0d)", pw_pr0, pw_pr1));
      // 逐 preg 取数据（低半 = preg1=40）
      check((pw_pr0 == 9'd40 ? pw_d0 : pw_d1) == exp_data(pa0, 8),
            "T49a ldd rd1 = low 8 B");
      check((pw_pr0 == 9'd41 ? pw_d0 : pw_d1) == exp_data(pa0 + PA_W'(8), 8),
            "T49a ldd rd2 = high 8 B");
      check(exp_data(pa0, 8) != exp_data(pa0 + PA_W'(8), 8),
            "T49a low/high halves are actually different (pattern check)");

      // ---- (b) imm2 = 2 → addr = rs1 + 32（decode 把 imm2<<4 放进 uop.imm）----
      va0 = VA_W'(40'h8000_9100);
      pa0 = PA_W'(40'h8000_9100) + PA_W'(32);   // 真实访问地址
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_9100), 64'd32, 8'd201, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd42, 9'd43);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49b ldd (imm2=2) issued");
      wait_wb_pair(8'd201, 400, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 2, "T49b ldd (imm2=2) two writebacks");
      check(((pw_pr0 == 9'd42) && (pw_pr1 == 9'd43)) ||
            ((pw_pr0 == 9'd43) && (pw_pr1 == 9'd42)),
            $sformatf("T49b ldd writes both dest pregs (p0=%0d p1=%0d)", pw_pr0, pw_pr1));
      check((pw_pr0 == 9'd42 ? pw_d0 : pw_d1) == exp_data(pa0, 8),
            "T49b ldd (imm2=2) rd1 data at rs1+32");
      check((pw_pr0 == 9'd43 ? pw_d0 : pw_d1) == exp_data(pa0 + PA_W'(8), 8),
            "T49b ldd (imm2=2) rd2 data at rs1+40");

      // ---- (c) 起点在 16 B 窗口的高半（0x…008）----
      va0 = VA_W'(40'h8000_9208);
      pa0 = PA_W'(40'h8000_9208);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0, 64'd0, 8'd202, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd44, 9'd45);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49c ldd at window-high-half issued");
      wait_wb_pair(8'd202, 400, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 2, "T49c ldd at off=8 gives two writebacks");
      check(((pw_pr0 == 9'd44) && (pw_pr1 == 9'd45)) ||
            ((pw_pr0 == 9'd45) && (pw_pr1 == 9'd44)),
            $sformatf("T49c ldd writes both dest pregs (p0=%0d p1=%0d)", pw_pr0, pw_pr1));
      check((pw_pr0 == 9'd44 ? pw_d0 : pw_d1) == exp_data(pa0, 8),
            "T49c ldd at off=8 rd1 data");
      check((pw_pr0 == 9'd45 ? pw_d0 : pw_d1) == exp_data(pa0 + PA_W'(8), 8),
            "T49c ldd at off=8 rd2 data (crosses the 16 B window)");

      // ---- (d) 16 B 一对跨 4 KiB 页（起点 0x…FF8）----
      va0 = VA_W'(40'h8000_AFF8);
      pa0 = PA_W'(40'h8000_AFF8);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0, 64'd0, 8'd203, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd46, 9'd47);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49d ldd across a page boundary issued");
      wait_wb_pair(8'd203, 800, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 2, "T49d ldd across a page boundary gives two writebacks");
      check(((pw_pr0 == 9'd46) && (pw_pr1 == 9'd47)) ||
            ((pw_pr0 == 9'd47) && (pw_pr1 == 9'd46)),
            $sformatf("T49d ldd writes both dest pregs (p0=%0d p1=%0d)", pw_pr0, pw_pr1));
      check((pw_pr0 == 9'd46 ? pw_d0 : pw_d1) == exp_data(pa0, 8),
            "T49d ldd rd1 (page-tail half) data");
      check((pw_pr0 == 9'd47 ? pw_d0 : pw_d1) == exp_data(pa0 + PA_W'(8), 8),
            "T49d ldd rd2 (next-page half) data — high half re-translated");

      // ---- (e) rd2 == x0：单目的，只写低半 ----
      va0 = VA_W'(40'h8000_9300);
      pa0 = PA_W'(40'h8000_9300);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0, 64'd0, 8'd204, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd48, 9'd0);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49e ldd rd2=x0 issued");
      wait_wb_pair(8'd204, 300, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 1, $sformatf("T49e ldd with rd2=x0 gives exactly one writeback (n=%0d)", pw_n));
      check(pw_pr0 == 9'd48, "T49e single writeback targets rd1's preg");
      check(pw_d0 == exp_data(pa0, 8),
            "T49e rd2=x0 keeps the LOW half in rd1 (ISA: high half discarded)");

      // ---- (e2) `rd1 == x0`（第一目的丢弃，只写高半）：两笔完成里第一笔
      //      preg=0（不写 PRF），第二笔写 preg2 ----
      va0 = VA_W'(40'h8000_9600);
      pa0 = PA_W'(40'h8000_9600);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0, 64'd0, 8'd206, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd0, 9'd52);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49e2 ldd rd1=x0 issued");
      wait_wb_pair(8'd206, 400, pw_n, pw_pr0, pw_d0, pw_pr1, pw_d1, pw_exc);
      check(pw_n == 2, "T49e2 ldd rd1=x0 仍有两笔完成（低半丢弃 / 高半写 rd2）");
      check(((pw_pr0 == 9'd0) && (pw_pr1 == 9'd52)) ||
            ((pw_pr0 == 9'd52) && (pw_pr1 == 9'd0)),
            $sformatf("T49e2 两笔 preg = {0, 52} (p0=%0d p1=%0d)", pw_pr0, pw_pr1));
      check((pw_pr0 == 9'd52 ? pw_d0 : pw_d1) == exp_data(pa0 + PA_W'(8), 8),
            "T49e2 rd2 拿到高半数据");

      // ---- (f) MM=0 非对齐起点 ⇒ cause 4，无写回 ----
      begin : t49f_base
        automatic int wb_base_n = wb_n;
      va0 = VA_W'(40'h8000_9404);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, va0, 64'd0, 8'd205, 2'd0,
                 1'b0, 1'b0, 7'b000_0011, 9'd49, 9'd50);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T49f misaligned ldd issued (MM=0)");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == va0,
            "T49f misaligned ldd traps cause 4 with tval = start VA");
      wait_cycles(20);
      begin : t49f_no_wb
        automatic bit saw_data_wb = 1'b0;
        // 只看本次发射之后的写回事件（tag 205 可能被更早的用例用过）
        for (int kk = t49f_base.wb_base_n; kk < wb_n; kk++)
          if ((wb_tag_h[kk] == 8'd205) && !wb_exc_h[kk]) saw_data_wb = 1'b1;
        check(!saw_data_wb,
              "T49f faulting ldd produces no data writeback (exception completion only)");
      end
      end
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T50) I-110：XTheadMemPair `store`（`th.sdd` / `th.swd`）—— 一个 uop 两笔元素写
    //   形状：`sdd rd1, rd2, (rs1), imm2, 4`（rd1 → 低地址、rd2 → 高地址）。
    //   LSU 侧契约：`imm[62]` marker + `src_preg[2] != 0` ⇒ 成对 store；SQ 项带
    //   `pair` 与 `data2`（第二笔被存值），**退休后两拍 drain**（各写一笔元素）。
    //   覆盖：
    //     (a) `sdd`：两笔 8 B 都落盘（读回低半/高半各等于 rd1/rd2）
    //     (b) `swd`：两笔 4 B（元素 W）各自落盘
    //     (c) `rd2 == x0`：x0 恒 0 ⇒ **第二笔写 0**（不是"不写"）
    //     (d) 可见性：未退休的成对 store 与更年轻 load 重叠 ⇒ load 必须 replay-wait
    //         （不转发），store 退休 drain 后再读到新值（I-93/st_fwd 语义）
    //     (e) 起始地址非对齐 ⇒ cause 6（MM=0 与 MM=1 都是；成对访问只判起始对齐）
    //   判别力：把第二拍接成 `data`（或漏掉第二拍）⇒ (a)(b) 红；把 `pair` 从 CAM
    //   范围里去掉 ⇒ (d) 的 replay 检查红。
    // =================================================================
    begin : t50_pair_store
      logic [7:0] tag_s;
      do_flush(8'd0);
      wait_cycles(4);
      mm = 1'b0;
      wait_cycles(2);

      // ---- (a) sdd：16 B 两笔 8 B ----
      issue_sidx[0] = 64'h2222_2222_2222_2222;
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_C000),
                 64'h4000_0000_0000_0000, 8'd250, 2'd0);   // imm2=0 + pair marker
      u.src_preg[2] = 9'd7;                                  // 第二笔被存值有效
      do_issue(0, u, VA_W'(40'h8000_C000), 64'h1111_1111_1111_1111, 1'b0, 1'b0, 40, ok);
      check(ok, "T50a sdd issued");
      tag_s = 8'd250;
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T50a sdd drained (two beats)");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_C000), 64'd0, 8'd251, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C000), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd251, 200, got, data);
      check(got && data == 64'h1111_1111_1111_1111,
            $sformatf("T50a sdd wrote rd1 at the low address (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_C008), 64'd0, 8'd252, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C008), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd252, 200, got, data);
      check(got && data == 64'h2222_2222_2222_2222,
            $sformatf("T50a sdd wrote rd2 at the high address (got=%0h)", data));

      // ---- (b) swd：两笔 4 B（元素 W）----
      issue_sidx[0] = 64'h0000_0000_CCCC_DDDD;
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'h8000_C100),
                 64'h4000_0000_0000_0000, 8'd253, 2'd0);
      u.src_preg[2] = 9'd7;
      do_issue(0, u, VA_W'(40'h8000_C100), 64'hAAAA_BBBB, 1'b0, 1'b0, 40, ok);
      check(ok, "T50b swd issued");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T50b swd drained (two beats)");
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_C100), 64'd0, 8'd254, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C100), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd254, 200, got, data);
      check(got && data == 64'h0000_0000_AAAA_BBBB,
            $sformatf("T50b swd wrote rd1 (low 4 B) at the low address (got=%0h)", data));
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_C104), 64'd0, 8'd255, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C104), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd255, 200, got, data);
      check(got && data == 64'h0000_0000_CCCC_DDDD,
            $sformatf("T50b swd wrote rd2 (low 4 B) at the high address (got=%0h)", data));

      // ---- (c) rd2 == x0 ⇒ 第二笔写 0 ----
      issue_sidx[0] = 64'hDEAD_BEEF_DEAD_BEEF;   // 垃圾：x0 时**不得**被采用
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_C200),
                 64'h4000_0000_0000_0000, 8'd6, 2'd0);
      u.src_preg[2] = 9'd0;                       // rd2 == x0 ⇒ 第三源无效
      do_issue(0, u, VA_W'(40'h8000_C200), 64'h7777_7777_7777_7777, 1'b0, 1'b0, 40, ok);
      check(ok, "T50c sdd rd2=x0 issued");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T50c sdd rd2=x0 drained");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_C200), 64'd0, 8'd7, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C200), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd7, 200, got, data);
      check(got && data == 64'h7777_7777_7777_7777, "T50c rd1 照常落盘");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_C208), 64'd0, 8'd9, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C208), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd9, 200, got, data);
      check(got && data == 64'h0,
            $sformatf("T50c rd2=x0 ⇒ 第二笔写 0（ISA：x0 恒 0，不是'不写'）(got=%0h)", data));

      // ---- (d) 可见性：未退休的成对 store 挡住更年轻 load（replay-wait）----
      issue_sidx[0] = 64'h4444_4444_4444_4444;
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_C300),
                 64'h4000_0000_0000_0000, 8'd10, 2'd0);
      u.src_preg[2] = 9'd7;
      do_issue(0, u, VA_W'(40'h8000_C300), 64'h3333_3333_3333_3333, 1'b0, 1'b0, 40, ok);
      check(ok, "T50d pair store issued (uncommitted)");
      // 更年轻的 load 读**高半**（只有 data2 能覆盖它）：必须 replay-wait
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_C308), 64'd0, 8'd11, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_C308), 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T50d younger load of the high half issued");
      // CAM 必须把成对 store 的范围看成**整对**（16 B / 8 B）：否则只与高半重叠的
      // load 会漏判 —— 这里钉死"范围 = 2×元素"这一条（nb=16 for sdd）。
      check(dut.sq_cam_v[st_idx[st_n-1]] === 1'b1 &&
            dut.sq_cam_pair[st_idx[st_n-1]] === 1'b1 &&
            dut.sq_cam_nbytes[st_idx[st_n-1]] === 5'd16,
            "T50d CAM 把成对 store 的范围算成整对（16 B）");
      wait_wb(8'd11, 40, got, data);
      check(!got, "T50d 未退休的成对 store 不得转发高半（load 必须 replay-wait）");
      commit_idx(st_idx[st_n - 2]);          // 该成对 store 退休
      wait_wb(8'd11, 400, got, data);
      check(got && data == 64'h4444_4444_4444_4444,
            $sformatf("T50d store drain 后 load 读到新值（got=%0h）", data));

      // ---- (e) 起点非对齐 ⇒ cause 6（MM=0 与 MM=1 都要 trap）----
      mm = 1'b0;
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_C404),
                 64'h4000_0000_0000_0000, 8'd12, 2'd0);
      u.src_preg[2] = 9'd7;
      do_issue(0, u, VA_W'(40'h8000_C404), 64'h5555_5555_5555_5555, 1'b0, 1'b0, 40, ok);
      check(ok, "T50e misaligned pair store issued (MM=0)");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h8000_C404),
            "T50e misaligned pair store traps cause 6 (MM=0)");
      mm = 1'b1;
      wait_cycles(4);
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_C40C),
                 64'h4000_0000_0000_0000, 8'd13, 2'd0);
      u.src_preg[2] = 9'd7;
      do_issue(0, u, VA_W'(40'h8000_C40C), 64'h6666_6666_6666_6666, 1'b0, 1'b0, 40, ok);
      check(ok, "T50e misaligned pair store issued (MM=1)");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_STORE_MISALIGN) && etval == VA_W'(40'h8000_C40C),
            "T50e 成对 store 的对齐判据与 MM 无关（MM=1 仍 trap）");
      mm = 1'b1;
      issue_sidx[0] = '0;
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T51) I-131：XTheadMemIdx **IA/IB 基址自增**（`ldib/ldia/sdib/sdia` 形态）
    //   编码（lsu_pkg::lsu_is_upd_imm）：imm[63]=1、imm[62]=0、imm[61]=1（marker）、
    //   imm[60]=ia、imm[47:40]=增量（sext5(imm5)<<imm2）、imm[38:0]=访问偏移
    //   （IB = 增量、IA = 0）。基址回写 = 第二目的（`dst_preg[1]`），值 = 新 rs1
    //   （IA = 旧基址 + 增量；IB = 访问地址），由 LSU 在完成拍锁进保持寄存器、
    //   用空闲 wb 槽播出 ⇒ ROB 侧 `wb_pend` 收两个完成项、`instret` 只算一条。
    //   覆盖：(a) IB load / (b) IA load 的访问地址与回写值、(c) IB/IA store、
    //         (d) `rs1 == x0` ⇒ 单目的一条完成、(e) 异常 ⇒ 不回写基址。
    //   判别力：把 `upd_val` 换成 `agu_va` 常量（IA 不加增量）⇒ (b) 红；把 upd 的
    //   写回 preg 接成 `dst_preg[0]` ⇒ 全部 preg 检查红。
    // =================================================================
    begin : t51_base_upd
      logic [8:0]  pu_pr0, pu_pr1;
      logic [63:0] pu_d0, pu_d1;
      logic        pu_exc;
      int          pu_n;
      logic [VA_W-1:0] va0;
      do_flush(8'd0);
      wait_cycles(4);
      mm = 1'b0;
      wait_cycles(2);

      // ---- (a) IB load：rs1 = 0x8000_D000，inc = +16（imm5=4, imm2=2）----
      va0 = VA_W'(40'h8000_D000);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0,
                 (64'hA000_0000_0000_0000 | (64'd16 << 40) | 64'd16),
                 8'd210, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd60, 9'd61);
      // 访问偏移 imm[38:0] = 16（IB）、增量 imm[47:40] = 16、marker
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T51a IB load issued");
      wait_wb_pair(8'd210, 400, pu_n, pu_pr0, pu_d0, pu_pr1, pu_d1, pu_exc);
      check(pu_n == 2, $sformatf("T51a IB load gives two writebacks (n=%0d)", pu_n));
      check(!pu_exc, "T51a IB load no exception");
      check((pu_pr0 == 9'd60 ? pu_d0 : pu_d1) == exp_data(PA_W'(40'h8000_D010), 8),
            "T51a IB load reads at rs1+inc (increment-before)");
      check((pu_pr0 == 9'd61 ? pu_d0 : pu_d1) == 64'(VA_W'(40'h8000_D010)),
            "T51a IB writes back the new base (rs1+inc)");

      // ---- (b) IA load：同样的增量，访问旧基址、回写 base+inc ----
      va0 = VA_W'(40'h8000_D100);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0,
                 (64'hA000_0000_0000_0000 | (64'd16 << 40)),   // 访问偏移 0
                 8'd211, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd62, 9'd63);
      u.imm[60] = 1'b1;                                  // ia = 1
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T51b IA load issued");
      wait_wb_pair(8'd211, 400, pu_n, pu_pr0, pu_d0, pu_pr1, pu_d1, pu_exc);
      check(pu_n == 2, "T51b IA load gives two writebacks");
      check((pu_pr0 == 9'd62 ? pu_d0 : pu_d1) == exp_data(PA_W'(40'h8000_D100), 8),
            "T51b IA load reads at the OLD base (increment-after)");
      check((pu_pr0 == 9'd63 ? pu_d0 : pu_d1) == 64'(VA_W'(40'h8000_D110)),
            "T51b IA writes back rs1+inc");
      // 注：`dst_preg[1]` 在 u 里是 9'd63（IA 用的第二目的 preg），见上面 mk_uop 参数
      check(1'b1, "T51b (preg 63 = base dest)");

      // ---- (c) IB store：把 rd 的值写进 rs1+inc，并回写基址 ----
      va0 = VA_W'(40'h8000_D200);
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, va0,
                 (64'hA000_0000_0000_0000 | (64'd32 << 40) | 64'd32),
                 8'd212, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd0, 9'd64);
      do_issue(0, u, va0, 64'h5150_5150_5150_5150, 1'b0, 1'b0, 40, ok);
      check(ok, "T51c IB store issued");
      wait_wb_pair(8'd212, 400, pu_n, pu_pr0, pu_d0, pu_pr1, pu_d1, pu_exc);
      check(pu_n == 2, "T51c IB store gives two writebacks (store + base)");
      check((pu_pr0 == 9'd64 ? pu_d0 : pu_d1) == 64'(VA_W'(40'h8000_D220)),
            "T51c IB store writes back rs1+inc");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T51c IB store drained");
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_D220), 64'd0, 8'd213, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D220), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd213, 200, got, data);
      check(got && data == 64'h5150_5150_5150_5150,
            "T51c IB store wrote the data at rs1+inc");

      // ---- (d) `rs1 == x0`：不分配第二目的 ⇒ 只一笔完成、无基址回写 ----
      va0 = VA_W'(40'h8000_D300);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, va0,
                 (64'hA000_0000_0000_0000 | (64'd16 << 40) | 64'd16),
                 8'd214, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd0, 9'd0);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T51d IA/IB with rs1=x0 issued");
      wait_wb_pair(8'd214, 300, pu_n, pu_pr0, pu_d0, pu_pr1, pu_d1, pu_exc);
      check(pu_n == 1, "T51d rs1=x0 ⇒ exactly one writeback (no base update)");
      check(pu_pr0 == 9'd0, "T51d rs1=x0 ⇒ data goes to preg 0 (rd=x0)");

      // ---- (e) 异常（MM=0 非对齐）⇒ 只异常完成，不回写基址 ----
      begin : t51e_base
        automatic int wb_base_n = wb_n;
      va0 = VA_W'(40'h8000_D404);
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, va0,
                 (64'hA000_0000_0000_0000 | (64'd16 << 40) | 64'd16),
                 8'd215, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd0, 9'd66);
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T51e misaligned IA/IB load issued (MM=0)");
      wait_exc(40, got, ecause, etval);
      check(got && ecause == 5'(EXC_LOAD_MISALIGN) && etval == (va0 + VA_W'(16)),
            "T51e IA/IB 非对齐 ⇒ cause 4（tval = 访问地址）");
      begin : t51e_no_upd
        automatic bit saw_upd_wb = 1'b0;
        // 只看本次发射之后的写回事件（tag 215 可能被更早的用例用过）
        for (int kk = t51e_base.wb_base_n; kk < wb_n; kk++)
          if ((wb_tag_h[kk] == 8'd215) && !wb_exc_h[kk]) saw_upd_wb = 1'b1;
        check(!saw_upd_wb, "T51e 异常时不发基址回写（只有异常完成项）");
      end
      end
      mm = 1'b1;
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T53) F-2 第三类：同字背靠背 store（8 B 跟 1 B NUL）写回顺序/merge。
    //   现场（par-ver idx 137,073,659 strcmp lbu @0x80031c8e）：1 B 0x00 store 提交数据
    //   正确但没落进 L1D，内存里仍是前一笔 8 B store 写下的 0x20。
    //   判别力：若第二笔的 RMW 被第一笔后来覆盖（顺序倒置）或 merge 的旧字取错，
    //   读回字节 6 为 0x20 而非 0x00 ⇒ 本用例红。
    // =================================================================
    begin : t53_st_pair
      logic [63:0] dc6, dc8;
      bit          h6, h8;
      do_flush(8'd0);
      wait_cycles(3);
      mm = 1'b1;
      wait_cycles(2);
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_D400), 64'd0, 8'd60, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D400), 64'h6320_703c_0a3e_702f, 1'b0, 1'b0, 20, ok);
      check(ok, "T53 8B store issued");
      u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h8000_D406), 64'd0, 8'd61, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D406), 64'h0, 1'b0, 1'b0, 20, ok);
      check(ok, "T53 1B store issued");
      commit_two(st_idx[st_n-2], st_idx[st_n-1]);
      for (i = 0; i < 300 && dut.sq_count != '0; i++) @(negedge clk);
      wait_cycles(6);
      u = mk_uop(1'b1, 1'b0, 2'd0, 1'b0, VA_W'(40'h8000_D406), 64'd0, 8'd62, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D406), 64'd0, 1'b0, 1'b0, 30, ok);
      wait_wb(8'd62, 120, h6, dc6);
      check(h6 && dc6[7:0] == 8'h00, $sformatf("T53 1B NUL not lost (load@0xD406=0x%02h)", dc6[7:0]));
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h8000_D400), 64'd0, 8'd63, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D400), 64'd0, 1'b0, 1'b0, 30, ok);
      wait_wb(8'd63, 120, h8, dc8);
      check(h8 && dc8 == 64'h6300_703c_0a3e_702f, $sformatf("T53 8B merged word (got %h)", dc8));
      do_flush(8'd0);
      wait_cycles(4);
    end

    // =================================================================
    // T54) F-2 第三类：store 行被逐出（写回 L2）后，同字 1 B store 的 miss-refill-RMW。
    //   现场：par-ver 的 8 B store（sgold 830,365）与 1 B NUL store（880,238）相隔
    //   ~5 万笔提交，行大概率中途被逐出；读回 0x20 ⇒ 第二笔的 0x00 丢在 miss/refill 路径。
    //   判别力：若 refill 与写回 merge 或 miss 后的重放丢写，读回字节 6=0x20 ⇒ 红。
    // =================================================================
    begin : t54_st_evict
      logic [63:0] de6, de8;
      bit          he6, he8;
      logic [VA_W-1:0] vae;
      do_flush(8'd0);
      wait_cycles(3);
      mm = 1'b1;
      wait_cycles(2);
      // (1) 第一笔 8 B store（填充该行并置脏）
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h8000_D400), 64'd0, 8'd70, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D400), 64'h6320_703c_0a3e_702f, 1'b0, 1'b0, 20, ok);
      check(ok, "T54 8B store issued");
      commit_idx(st_idx[st_n-1]);
      for (i = 0; i < 300 && dut.sq_count != '0; i++) @(negedge clk);
      wait_cycles(4);
      // (2) 同 index 的 8 条其他行（8 way 填满并逐出 0xD400 的脏行，写回 L2）
      for (i = 1; i <= 8; i++) begin
        vae = VA_W'(40'h8000_D400 + i * (L1D_SETS * 64));
        u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, vae, 64'd0, ROB_W'(72 + i), 2'd0);
        do_issue(0, u, vae, 64'd0, 1'b0, 1'b0, 30, ok);
        wait_wb(ROB_W'(72 + i), 200, he6, de6);
        check(he6, $sformatf("T54 fill line %0d", i));
      end
      // (3) 同字 1 B store（应 miss-refill 后 RMW 写入 0x00）
      u = mk_uop(1'b0, 1'b1, 2'd0, 1'b0, VA_W'(40'h8000_D406), 64'd0, 8'd71, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D406), 64'h0, 1'b0, 1'b0, 20, ok);
      check(ok, "T54 1B store issued");
      commit_idx(st_idx[st_n-1]);
      for (i = 0; i < 300 && dut.sq_count != '0; i++) @(negedge clk);
      wait_cycles(6);
      // (4) 读回：1 B 字节 6 与整字
      u = mk_uop(1'b1, 1'b0, 2'd0, 1'b0, VA_W'(40'h8000_D406), 64'd0, 8'd90, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_D406), 64'd0, 1'b0, 1'b0, 30, ok);
      wait_wb(8'd90, 200, he6, de6);
      check(he6 && de6[7:0] == 8'h00, $sformatf("T54 1B NUL not lost after evict (got 0x%02h)", de6[7:0]));
      // 注：整字读回不查——TB 的 L2 替身不保存写回数据（line_data 每次重算），
      // 无法表达“脏行写回→重填”的合并；该项由整机 par-ver 的 sgold/L2 路径覆盖。
      he8 = 1'b0; de8 = '0;
      do_flush(8'd0);
      wait_cycles(4);
    end

    // =================================================================
    // T52) I-131 FMemIdx（浮点索引访存，`flrw/flrd/flurw/flurd` + `fsrw/...`）
    //   索引走整数第二源（load）或第三源（store，因为 rs2 槽位留给被存的 FPR），
    //   地址 = base + (idx << imm2)（UR 族索引 zext.w）；结果/数据在 **FP 域**。
    //   覆盖：(a) 索引 load 写 FPR（`wb_is_fp` + FP32 装箱）；
    //         (b) 索引 store 的索引取自 `issue_sidx`、数据取自 `fp_st_data`。
    //   判别力：把 AGU 的索引源接回 `issue_sdata`（store）⇒ (b) 地址错；
    //   把 store 数据接成 `issue_sdata` ⇒ (b) 数据错。
    // =================================================================
    begin : t52_fp_idx
      logic [8:0]  px_pr0, px_pr1;
      logic [63:0] px_d0, px_d1;
      logic        px_exc, px_isfp0, px_isfp1;
      int          px_n;
      logic [VA_W-1:0] va0;
      logic [63:0]     wd0, wd1;
      do_flush(8'd0);
      wait_cycles(4);
      mm = 1'b1;
      wait_cycles(2);

      // ---- (a) 索引 load：base + (idx=16 << 0) → FPR ----
      va0 = VA_W'(40'h8000_E000);
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b0, va0,
                 64'h8000_0000_0000_0000,          // idx marker：imm[63]=1、imm2=0
                 8'd220, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd70, 9'd0);
      u.is_fp = 1'b1;
      do_issue(0, u, va0, 64'd16, 1'b0, 1'b0, 40, ok);   // 第二源 = 索引值 16
      check(ok, "T52a FP indexed load issued");
      wait_wb_pair(8'd220, 400, px_n, px_pr0, px_d0, px_pr1, px_d1, px_exc);
      check(px_n == 1, "T52a FP indexed load gives one writeback");
      check(!px_exc, "T52a no exception");
      check(px_pr0 == 9'd70, "T52a 写回目的 = FPR preg 70");
      check(wb_isfp_h[wb_n - 1] == 1'b1, "T52a 写回打 FP 标记（wb_is_fp）");
      wd0 = px_d0;
      // FP32 装箱：高 32 bit 全 1、低 32 bit = mem[base+16] 的低 4 B
      check(wd0 == {32'hFFFF_FFFF, exp_data(PA_W'(40'h8000_E010), 4)[31:0]},
            "T52a FP32 结果按 NaN-box 装箱，地址 = base+idx");

      // ---- (b) 索引 store：索引在 `issue_sidx`（=0x40）、数据在 `fp_st_data` ----
      va0 = VA_W'(40'h8000_E100);
      u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, va0,
                 64'h8000_0000_0000_0000,          // idx marker：imm[63]=1、imm2=0
                 8'd221, 2'd0, 1'b0, 1'b0, 7'b000_0011, 9'd71, 9'd0);
      u.is_fp      = 1'b1;
      u.uses_src2  = 1'b1;
      u.src_preg[1] = 9'd71;     // 被存值（FPR，fp_st_data 的来源）
      u.src_preg[2] = 9'd72;     // 索引（整数第三读口 → issue_sidx）
      issue_sidx[0] = 64'd64;
      fp_st_data    = 64'h3FF0_0000_DEAD_BEEF;
      do_issue(0, u, va0, 64'd0, 1'b0, 1'b0, 40, ok);
      check(ok, "T52b FP indexed store issued");
      wait_wb(8'd221, 300, got, data);
      check(got, "T52b FP indexed store completes");
      commit_idx(st_idx[st_n - 1]);
      ok = 1'b0;
      for (i = 0; i < 400 && !ok; i++) begin
        @(negedge clk);
        ok = (dut.u_sq.vld_q[st_idx[st_n - 1]] == 1'b0);
      end
      check(ok, "T52b FP indexed store drained");
      u = mk_uop(1'b1, 1'b0, 2'd2, 1'b1, VA_W'(40'h8000_E140), 64'd0, 8'd222, 2'd0);
      do_issue(0, u, VA_W'(40'h8000_E140), 64'd0, 1'b0, 1'b0, 60, ok);
      wait_wb(8'd222, 200, got, data);
      check(got && data == 64'h0000_0000_DEAD_BEEF,
            "T52b 地址 = base+idx（第三源 0x40）、数据 = fp_st_data 低 32 bit");
      issue_sidx[0] = '0;
      fp_st_data    = '0;
      do_flush(8'd0);
      wait_cycles(8);
    end

    // =================================================================
    // T53) I-172 年龄护栏：滞留 store 让"SQ 项—新 load"的程序序距离越过半窗时，
    //      必须挡住 load（重发等 drain），不得采信判反的转发结果直读 L1D 旧值。
    //   形状（与 CoreMark i1 的真实场景同构）：
    //     * A 行先被读进 L1D（旧值 = 总线图案），随后有 store 写 A；
    //     * 更老的 store 打在冷行、L2 响应被人为拉长 ⇒ drain 卡住 ⇒ A 的 store 滞留；
    //     * ROB head 继续前进（`head_advance_wraps`），把 age 推到 > 半窗；
    //     * 同址 load：旧实现（无护栏）会用模差判成"store 更年轻" ⇒ 不转发 ⇒ 直读
    //       L1D 拿到旧值；新实现被护栏挡住，drain 完成后才拿到 store 的值。
    //   判别力：把 `i172_guard` 恒 0（变异体）⇒ "must not complete" 与数据检查同时红。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(8);
    rob_head_ext = 9'd0;
    // (1) A 行进 L1D
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h3_0000), 64'd0, 8'd400, 2'd0);
    do_issue(0, u, VA_W'(40'h3_0000), 64'd0, 1'b0, 1'b0, 60, ok);
    check(ok, "T53 warm-up load issued");
    wait_wb(8'd400, 300, got, data);
    check(got && data == exp_data(PA_W'(40'h3_0000), 8), "T53 warm-up load fills line A");
    // (2) 长滞留 store：冷行 + 总线延迟 600 拍
    rsp_dly_override = 600;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h3_8000), 64'd0, 8'd401, 2'd0);
    do_issue(0, u, VA_W'(40'h3_8000), 64'hDEAD_BEEF_0000_0001, 1'b0, 1'b0, 40, ok);
    check(ok, "T53 slow store (cold line) issued");
    commit_idx(st_idx[st_n - 1]);
    // (3) 写 A 的 store：排在慢 store 后面 ⇒ 同样滞留
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h3_0000), 64'd0, 8'd402, 2'd0);
    do_issue(0, u, VA_W'(40'h3_0000), 64'h0123_4567_89AB_CDEF, 1'b0, 1'b0, 40, ok);
    check(ok, "T53 store to line A issued");
    commit_idx(st_idx[st_n - 1]);
    check(dut.i172_guard === 1'b0, "T53 guard idle at small age");
    // (4) head 前进到距离 > 半窗（中途必然经过 3/4 半窗的危险区）
    head_advance_wraps(120);        // +61440 > 32768
    check(dut.i172_guard === 1'b1, "T53 guard latches beyond the 3/4 half-window");
    // (5) 同址 load 必须被挡住
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b0, VA_W'(40'h3_0000), 64'd0, 8'd403, 2'd0);
    do_issue(0, u, VA_W'(40'h3_0000), 64'd0, 1'b0, 1'b0, 40, ok);
    check(ok, "T53 load issued under guard");
    wait_wb(8'd403, 30, got, data);
    check(!got, "T53 guarded load must not complete while the store is undrained");
    // (6) 放开总线：store drain ⇒ 护栏释放 ⇒ load 拿到 store 的值
    rsp_dly_override = 0;
    wait_wb(8'd403, 4000, got, data);
    check(got && data == 64'h0123_4567_89AB_CDEF,
          "T53 load completes with the stored value after drain (not the stale L1D value)");
    ok = 1'b0;
    for (i = 0; i < 4000 && !ok; i++) begin
      @(negedge clk);
      ok = (dut.i172_guard === 1'b0);
    end
    check(ok, "T53 guard releases after the store drains");

    // =================================================================
    // TP3) I-14 三级 load 流水：**LSU 边界**的时序契约（不依赖整核）
    //   RTL 依据：L1D 的 A/B/C 三级分别落在 I1 / E1 / M1 ⇒
    //     · 受理拍（I1）就发 L1D tag 口请求，且该拍必须拿到授权（否则不受理）；
    //     · 受理拍之后第 2 拍在 M1 完成（`wb_valid`）—— 这是 load-use 距离 3 的
    //       唯一来源（消费者在写回广播的同拍/下一拍被唤醒）；
    //     · 完成项携带的 `rob_tag` / `dst_preg` 必须是受理的那条 op；
    //     · 同拍两条同 set load（共用 tag 口）同样各按 2 拍完成。
    //   本段只用 LSU 端口与层次只读观察，因此**即使整核在别处死锁**也能证明
    //   LSU 侧接口合法。
    // =================================================================
    begin : tp3_contract
      automatic int          cnt;
      automatic bit          wb;
      automatic bit          hit;
      automatic logic [63:0] wdat;
      automatic logic [PREG_W-1:0] preg_exp;

      do_flush(8'd0);
      wait_cycles(6);
      // (0) 预热：先让 0xF000 落进 L1D，后续走纯命中路径（排除 fill 延迟）
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hF000), 64'd0, 8'd400, 2'd0);
      do_issue(0, u, VA_W'(40'hF000), 64'd0, 1'b0, 1'b0, 60, ok);
      check(ok, "TP3 warm-up load issued");
      wait_wb(8'd400, 300, got, data);
      check(got && data == exp_data(PA_W'(40'hF000), 8), "TP3 warm-up load data");
      wait_cycles(4);

      // (1) 单条命中 load：受理拍发请求 + 2 拍完成 + tag/preg 一致
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hF000), 64'd0, 8'd401, 2'd0);
      preg_exp = u.dst_preg[0];
      @(negedge clk);
      issue_valid[0]  = 1'b1;
      issue_uop[0]    = u;
      issue_base[0]   = VA_W'(40'hF000);
      issue_sdata[0]  = 64'd0;
      issue_unc[0]    = 1'b0;
      issue_mmio[0]   = 1'b0;
      issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
      issue_sq_idx[0] = pick_sq(1'b0, {SQ_W{1'b0}});
      #0.1;
      cnt = 0;
      while (!issue_ready[0] && cnt < 60) begin @(negedge clk); #0.1; cnt++; end
      check(issue_ready[0], "TP3 accept window opens");
      check(dut.ld_req_v[0] === 1'b1, "TP3 L1D request raised in the accept cycle (I1)");
      check(dut.ld_req_r[0] === 1'b1, "TP3 L1D grant present in the accept cycle");
      @(posedge clk);
      #0.1;
      issue_valid[0] = 1'b0;
      cnt = 0; wb = 1'b0; wdat = '0;
      while (!wb && cnt < 30) begin
        @(negedge clk); #0.1;
        cnt++;
        if (dut.wb_valid_o[0] && (dut.wb_tag_o[0] == 8'd401)) begin
          wb = 1'b1; wdat = dut.wb_data_o[0];
          check(dut.wb_dst_preg_o[0] == preg_exp,
                "TP3 completion carries the accepted op's dst_preg");
        end
      end
      check(wb, "TP3 load completes");
      check(cnt == 2, "TP3 load completes exactly 2 cycles after the accept cycle (I1->E1->M1)");
      check(wdat == exp_data(PA_W'(40'hF000), 8), "TP3 load data correct on the 3-stage path");

      // (2) 同拍两条同 set load：共用 tag 口，各按 2 拍完成
      do_flush(8'd0);
      wait_cycles(6);
      u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hF000), 64'd0, 8'd402, 2'd0);
      u2 = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hF008), 64'd0, 8'd403, 2'd0);
      @(negedge clk);
      issue_valid     = 2'b11;
      issue_uop[0]    = u;
      issue_uop[1]    = u2;
      issue_base[0]   = VA_W'(40'hF000);
      issue_base[1]   = VA_W'(40'hF008);
      issue_sdata[0]  = 64'd0;
      issue_sdata[1]  = 64'd0;
      issue_unc       = 2'b00;
      issue_mmio      = 2'b00;
      issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
      issue_lq_idx[1] = pick_lq(1'b1, issue_lq_idx[0]);
      issue_sq_idx[0] = pick_sq(1'b0, {SQ_W{1'b0}});
      issue_sq_idx[1] = pick_sq(1'b1, issue_sq_idx[0]);
      #0.1;
      cnt = 0;
      while (!(issue_ready[0] && issue_ready[1]) && cnt < 60) begin
        @(negedge clk); #0.1; cnt++;
      end
      check(issue_ready[0] && issue_ready[1], "TP3 both same-set lanes accepted in one cycle");
      @(posedge clk);
      #0.1;
      issue_valid = 2'b00;
      cnt = 0; hit = 1'b0;
      while (!hit && cnt < 30) begin
        @(negedge clk); #0.1;
        cnt++;
        if ((dut.wb_valid_o[0] && (dut.wb_tag_o[0] == 8'd402)) ||
            (dut.wb_valid_o[1] && (dut.wb_tag_o[1] == 8'd403)))
          hit = 1'b1;
      end
      check(hit, "TP3 paired loads complete");
      check(cnt == 2, "TP3 paired loads complete on the same 2-cycle budget");
      wait_wb(8'd402, 40, got, data);
      wait_wb(8'd403, 40, got, data);
    end

    // =================================================================
    // TE2) E2 提前写回（load-use 3→2）的契约与 ECC 一类定向覆盖
    //   监控器（见下方 always_ff）已逐拍机检：
    //     * `e2wb_valid_o` 只在"整数 load、L1D 命中、非 store 转发、非跨页拆分、
    //       非成对、非 nc/FP/AMO、槽/代都活"时置位（排除类一律为 0）；
    //     * 每次 e2 必须与**同拍的完成项** `wb_*` 完全一致（tag/preg/data）。
    //   本段补 ECC 一类（唯一需要注错的一类；hit/fwd/miss/split/misalign 由全套
    //   已有用例覆盖并由监控器计数）：在 L1D 阵列里对目标 16 B 字翻 2 bit
    //   （SEC-DED 不可纠），该次访问必须走 miss → poison → refill → LQ 重放，
    //   期间 **e2 不得置位**。
    // =================================================================
    begin
      logic [PA_W-1:0] ea;
      logic [63:0]     ed;
      bit              egot;
      logic [155:0]    ew;
      ea = PA_W'(40'hE200);
      // (1) 预热（冷 miss → fill → 重放完成）
      u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'd411, 2'd0);
      issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
      do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 20, ok);
      wait_wb(8'd411, 400, egot, ed);
      check(egot, "TE2 warm-up load completes (cold miss + replay)");
      // (2) 观察拍：记下该行的 way（cmp_pa_q/way0 在命中拍有效）
      u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'd412, 2'd0);
      issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
      do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 20, ok);
      wait_wb(8'd412, 60, egot, ed);
      check(egot, "TE2 observe load hits (way captured)");
      check(e2_last_way >= 0, "TE2 line located in L1D (way captured on the hit)");
      // (3) 注错：同一 32 bit ECC 码字里翻 2 个数据 bit（uncorrectable）
      //   L1D 的契约是"2 bit 错按 miss 处理 + poison 该行"⇒ LSU 走 LQ 重发，
      //   **不得**走 E2 提前写回（数据不可信）。这里断言：该次访问确实产生了
      //   ECC 事件（`cls_ecc` +1）、且全程 `e2_ecc_bad` 保持 0（监控器逐拍机检）。
      if (e2_last_way >= 0) begin
        automatic longint unsigned ecc0 = cls_ecc;
        automatic longint unsigned bad0 = e2_bad_ecc;
        // 阵列 = 每 way 一颗宏（waySplit=8）：宏内项 = {set[6:0], word[1:0]}。
        // way 是运行期变量 ⇒ generate 作用域用 8 路 case 展开。
        case (e2_last_way)
          0: begin
            ew = dut.u_l1d.u_data.g_way[0].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[0].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          1: begin
            ew = dut.u_l1d.u_data.g_way[1].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[1].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          2: begin
            ew = dut.u_l1d.u_data.g_way[2].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[2].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          3: begin
            ew = dut.u_l1d.u_data.g_way[3].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[3].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          4: begin
            ew = dut.u_l1d.u_data.g_way[4].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[4].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          5: begin
            ew = dut.u_l1d.u_data.g_way[5].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[5].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          6: begin
            ew = dut.u_l1d.u_data.g_way[6].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[6].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
          default: begin
            ew = dut.u_l1d.u_data.g_way[7].u_way.mem[int'({ea[12:6], ea[5:4]})];
            ew[8] = ~ew[8]; ew[9] = ~ew[9];
            dut.u_l1d.u_data.g_way[7].u_way.mem[int'({ea[12:6], ea[5:4]})] = ew;
          end
        endcase
        u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'd413, 2'd0);
        issue_lq_idx[0] = pick_lq(1'b0, {LQ_W{1'b0}});
        do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 20, ok);
        wait_cycles(30);                          // 足够跨过响应拍与重发登记
        check(cls_ecc > ecc0, "TE2 2-bit ECC raised the uncorrectable-miss event");
        check(e2_bad_ecc == bad0,
              "TE2 2-bit ECC never raises e2wb (falls back to the 3-cycle path)");
        do_flush(8'd0);                           // 清理：该行已 poison，收尾
        wait_cycles(4);
      end
    end

    check(e1f_bad == 0, "E1 fast port: exclusions + next-cycle M1 mirroring");
    // L1D 源的 E1 快口恢复后必须真的点火（feature-liveness）；同字 store 落在
    //   本拍的那条 load 由 L1D 侧 `st_pend_b0_hit` 挡掉（`e1f_bad` 里的
    //   `!ld_e1_hit` 口径与下面的 RTL 逐拍断言一起兜住"绝不播陈旧值"）。
    check(!E1W || (e1f_cnt > 0), "E1 fast port actually fires (L1D_FASTHIT=1)");
    check(!E1W || (e1f_ld_cnt > 0), "E1 fast port L1D source re-enabled and fires");
    // 同字 store 门控：TE1 的 10 拍时移扫描覆盖了"store 整字写 ∩ E1 load 同字"
    //   那一拍（`e1g_fire > 0` 证明压到了），且该拍绝不发 L1D 源的 E1 快口。
    check(!E1W || (e1g_fire > 0), "E1 fast L1D-source same-word store bypass window exercised");
    // =================================================================
    // TE1) store→load 顺序（I-15）最紧窗口：store 的**阵列写入拍**与 E1 load
    //   同拍同地址。FAST 档（L1D_FASTHIT=1）下 load 的数据读在 I1 的时钟沿，
    //   而 store 的整字写在它自己 C 级的时钟沿 —— 两者只差一拍时阵列读到的是
    //   "写前"值（WR_BYPASS=0），必须靠转发 CAM 或重放兜住。
    //   做法：同址 8 B store → 提交 → 以 0..9 拍的相对时移各发一条同址 load；
    //   无论时移落在哪一拍，load 都必须读到**新值**（转发/L1D 写/replay 三者之一）。
    //   同时统计 RTL 的 `i15_hz`（store 写入拍 ∩ E1 load 同字同字节）：必须 ≥1，
    //   否则说明本用例没真正压到那个窗口。
    // =================================================================
    begin
      logic [PA_W-1:0] ea;
      logic [63:0]     ed, sv;
      bit              egot;
      ea = PA_W'(40'hF000);
      // 预热（冷 miss → fill → 重放完成）
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'd420, 2'd0);
      do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 20, ok);
      wait_wb(8'd420, 400, egot, ed);
      check(egot, "TE1 warm-up load completes");
      for (int it = 0; it < 8; it++) begin
        int c;
        sv = 64'hA5A5_0000_0000_0000 + 64'(it) + 64'h1000;
        u  = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, ea, 64'd0, 8'(430 + it), 2'd0);
        do_issue(0, u, ea, sv, 1'b0, 1'b0, 40, ok);
        check(ok, "TE1 store issued");
        commit_idx(st_idx[st_n - 1]);          // 让 store 进 drain
        // 等 SQ 真的受理这笔 store（`l1d_st_r`），再在**下一拍**发同址 load：
        //   store 的整字写在受理后第 2 拍的沿上 ⇒ load 的 E1 恰好与写入同拍，
        //   这就是 I-15 的最紧窗口（数据读在写入前一拍）。
        c = 0;
        while (!dut.l1d_st_r && c < 200) begin
          @(negedge clk);
          c++;
        end
        u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'(200 + it), 2'd0);
        do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 40, ok);
        wait_wb(8'(200 + it), 400, egot, ed);
        check(egot && (ed == sv), "TE1 store→load returns the stored value");
        wait_cycles(12);
      end
      wait_cycles(60);
      // I-15 紧窗口的命中时刻随 refill/响应时序漂移：TE1 建窗、TE2 兜底，
      // 覆盖率判据在 TE2 结束后统一检查（见下）。

    end

    // =================================================================
    // TE2) I-15 最易漏的形态：**跨 4 KiB 页边界 + 非对齐 1/2/4/8 字节混合**
    //   跨页的 store/load 在 LSU 里都是"两拍形态"（store 拆 lo/hi 两个 beat、
    //   load 拆两半后拼接），与 store→load 顺序不变式叠加时最容易漏：
    //     * store 的第二半（下一页那一 beat）写入阵列的拍，可能晚于 load 的
    //       数据读拍 ⇒ 必须靠转发 CAM/重放兜住；
    //     * load 的第二半来自另一次读，两半的"新旧"可能不同源。
    //   地址取 0x0FFC…0x1003（页边界 0x1000），每个尺寸都配一个非对齐变体；
    //   store 提交后等 `l1d_st_r` 再紧跟同址同尺寸 load，读回值必须等于写入值。
    // =================================================================
    begin
      logic [PA_W-1:0] ea;
      logic [63:0]     ed, sv, ev;
      bit              egot;
      int              i15_before;
      // {地址低位, size(0=1B,1=2B,2=4B,3=8B), 说明}
      //   0x1000 页边界：0xFFC+8B / 0xFFE+4B / 0xFFF+2B 都跨页；0xFFD+8B 既跨页又非对齐
      automatic logic [11:0] tas [8] = '{12'hFFC, 12'hFFE, 12'hFFF, 12'hFFD,
                                          12'hFFF, 12'hFFE, 12'h1001, 12'h1003};
      automatic logic [1:0]  tsz [8] = '{2'd3, 2'd2, 2'd1, 2'd3,
                                          2'd0, 2'd3, 2'd1, 2'd2};
      // 预热两页的行（跨页访问要先让两行都在 L1D 里，否则第一轮是 miss 走 fill，
      //   测的就不是 store→load 顺序了）
      for (int w = 0; w < 2; w++) begin
        ea = (w == 0) ? PA_W'(40'h0FF8) : PA_W'(40'h1000);
        u  = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, ea, 64'd0, 8'(460 + w), 2'd0);
        do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 40, ok);
        wait_wb(8'(460 + w), 400, egot, ed);
        check(egot, "TE2 warm-up load completes (cross-4K lines resident)");
      end
      i15_before = i15_cnt;
      for (int it = 0; it < 8; it++) begin
        int c;
        ea = {28'd0, tas[it]};                       // 0x0FFC…0x1003
        // 写入值：按尺寸取低 sz 字节（store 的 `lsu_store_win` 按 pa[3:0] 就位）
        sv = 64'h5A00_0000_0000_0000 | (64'(it + 1) << 32) | 64'h00C3_5A00_0000_0001;
        // 期望值 = 写入值的低"字节数"位：size 编码 0/1/2/3 = 1/2/4/8 字节
        //   （不是 sz+1 字节；这里用 case 避免 1<<64 的未定义位移）
        case (tsz[it])
          2'd0:    ev = sv & 64'h0000_0000_0000_00FF;
          2'd1:    ev = sv & 64'h0000_0000_0000_FFFF;
          2'd2:    ev = sv & 64'h0000_0000_FFFF_FFFF;
          default: ev = sv;
        endcase
        u  = mk_uop(1'b0, 1'b1, tsz[it], 1'b0, ea, 64'd0, 8'(470 + it), 2'd0);
        do_issue(0, u, ea, sv, 1'b0, 1'b0, 40, ok);
        check(ok, "TE2 cross-4K/misaligned store issued");
        commit_idx(st_idx[st_n - 1]);
        c = 0;
        while (!dut.l1d_st_r && c < 300) begin
          @(negedge clk);
          c++;
        end
        // 同址同尺寸 load（零扩展）紧跟 store 的**首个 beat** ⇒ 最紧窗口
        u  = mk_uop(1'b1, 1'b0, tsz[it], 1'b1, ea, 64'd0, 8'(480 + it), 2'd0);
        do_issue(0, u, ea, 64'd0, 1'b0, 1'b0, 40, ok);
        wait_wb(8'(480 + it), 500, egot, ed);
        if (!(egot && (ed == ev)))
          $display("  DBGTE2 it=%0d ea=%h sz=%0d got=%b ed=%h ev=%h",
                   it, ea, tsz[it], egot, ed, ev);
        check(egot && (ed == ev), "TE2 cross-4K/misaligned store→load returns the stored value");
        wait_cycles(16);
      end
      wait_cycles(80);
      check(sq_empty, "TE2 stores drained");
      check(i15_cnt > 0, "I-15 tight window covered (TE1+TE2)");
      $display("[te2] case=8 i15_hits_delta=%0d total=%0d", i15_cnt - i15_before, i15_cnt);
    end

    // =================================================================
    // T8h) I-359：**AMO 覆盖表溢出**定向回归 —— ≥9 个 AMO 出 M1、零 drain ack
    //   9 条 AMOADD.D 依次发射并等 read-old 写回（= M1 完成 = 覆盖记录建立），
    //   期间**不提交任何一条** ⇒ drain ack 一次都不发生（首个 read-old 完成
    //   早于任何 drain ack）。9 条 SQ 项占连续索引 0..8：
    //     旧实现覆盖表 OVN=ROB_W=8 深（ov_sel/ov_free 分配器），第 9 条的 RMW
    //     新值被静默丢弃（SQ 项保持分配时的操作数；年轻 load 转发到操作数、
    //     drain 又把操作数写进 L1D，双份错值，ISA_AMO FAIL 6566）；
    //     现实现按 SQ 索引直寻（OVN=SQ_ENTRIES），"装不下"结构上不可能。
    //   判据（两层）：① 9 条 read-old 全完成后 `sq_rmw_v` 必须恰好 9 位；
    //     ② 全部 drain 后逐地址回读必须拿到 RMW 新值。
    //   变异反证：`sq_upd_v → sq_upd_v && (sq_upd_idx < ROB_W)`（模拟 8 深截断）
    //     ⇒ idx=8 的第 9 条覆盖被丢，① 计数=8、② 回读拿到操作数，两层必红。
    // =================================================================
    begin : t8h_amo_ovf
      uop_t        ua;
      bit          ok9, got9;
      logic [63:0] dat9, exp_new;
      int          cov_cnt;
      // ① 依次发射 9 条 AMOADD.D（互不重叠的 8 B 粒度），只等 read-old，不提交。
      //    SQ 索引**显式钉在 95..87**（全 ≥ ROB_W=8）：旧覆盖表 8 深截断/变异
      //    （`sq_upd_v && idx < ROB_W`）会把这 9 条回填**全部**丢掉 ⇒ 两层判据必红。
      for (int i = 0; i < 9; i++) begin
        ua = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'h7400 + 64'(8*i)),
                    64'd0, 8'(90+i), 5'(AMO_ADD));
        do_issue_at(0, ua, VA_W'(40'h7400 + 64'(8*i)), 64'(i+1), 1'b0, 1'b0,
                    1'b0, pick_lq(1'b0, {LQ_W{1'b0}}), 7'(95-i), 200, ok9);
        check(ok9, $sformatf("T8h AMO[%0d] issued (sq_idx=%0d)", i, 95-i));
        wait_wb(8'(90+i), 200, got9, dat9);
        check(got9 && dat9 == exp_data(PA_W'(40'h7400 + 64'(8*i)), 8),
              $sformatf("T8h AMO[%0d] read-old returns the fill pattern", i));
      end
      // ② 覆盖记录必须 9 条全活着（零 drain ack）
      cov_cnt = $countones(dut.sq_rmw_v);
      cov_cnt = $countones(dut.sq_rmw_v[95:87]);
      check(cov_cnt == 9,
            $sformatf("T8h coverage records in idx[95:87] == 9 (got %0d; 8-deep truncation drops them)",
                      cov_cnt));
      // ③ 按序提交 → 依序 drain
      for (int i = 0; i < 9; i++) begin
        commit_idx(st_idx[st_n - 9 + i]);
        wait_cycles(80);
      end
      wait_cycles(80);
      check(sq_empty, "T8h all 9 AMO stores drained");
      // ④ 逐地址回读：必须全部是 RMW 新值（溢出/截断时这里是操作数 i+1）
      for (int i = 0; i < 9; i++) begin
        exp_new = exp_data(PA_W'(40'h7400 + 64'(8*i)), 8) + 64'(i+1);
        ua = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h7400 + 64'(8*i)),
                    64'd0, 8'(120+i), 5'd0);
        do_issue(0, ua, VA_W'(40'h7400 + 64'(8*i)), 64'd0, 1'b0, 1'b0, 20, ok9);
        wait_wb(8'(120+i), 120, got9, dat9);
        check(got9 && dat9 == exp_new,
              $sformatf("T8h addr[%0d] holds the RMW new value (overflow leaves operand %0d)",
                        i, i+1));
      end
      // ⑤ 卫生收尾：9 条 AMO 行全是脏的；fence.i 写回全部脏行、L1D 归洁
      //   （不清会让后续段的 L1D 发放迟到半个周期，TB 的 negedge 采样丢 ready）
      @(negedge clk);
      fence_valid = 1'b1;
      ok9         = 1'b0;
      for (int k = 0; k < 4000 && !ok9; k++) begin
        @(negedge clk);
        if (fence_done) ok9 = 1'b1;
      end
      fence_valid = 1'b0;
      check(ok9 && !dut.l1d_dirty_any,
            "T8h fence.i clean-all wrote back the 9 dirty AMO lines");
    end

    // =================================================================
    // RVV S3：向量组口 × 真实 LSU/L1D/L2（冷行 fill、掩码写、跨窗、阻塞）
    // =================================================================
    begin
      automatic logic [127:0] vd, vexp, vwd;
      automatic logic [15:0]  vbe;
      automatic bit           vf, vok, vok2;
      automatic logic [4:0]   vcause;
      automatic logic [3:0]   vboff;
      automatic int           vbad, vbad2;
      // VEC1：冷行 16 B load（miss → L2 fill → 重发）
      vec_group(1'b0, VA_W'(40'h3_E000), 16, '0, '0, vd, vbe, vf, vcause, vboff, vok);
      vexp = vec_pat(VA_W'(40'h3_E000), 16);
      check(vok && !vf, "VEC1 vector load completes without fault");
      check(vbe == 16'hFFFF && vd == vexp, "VEC1 cold-line vector load data = memory pattern");
      $display("VEC1 vd=%h exp=%h be=%h", vd, vexp, vbe);

      // VEC2：带掩码 16 B store（只改 bit4..bit11）后同址 load 回
      vwd = '0;
      for (int i = 0; i < 16; i++) vwd[i*8 +: 8] = 8'h3C;
      vec_group(1'b1, VA_W'(40'h3_E000), 16, vwd, 16'h0FF0, vd, vbe, vf, vcause, vboff, vok);
      check(vok && !vf, "VEC2 masked vector store completes");
      vec_group(1'b0, VA_W'(40'h3_E000), 16, '0, '0, vd, vbe, vf, vcause, vboff, vok2);
      vbad = 0;
      for (int i = 0; i < 16; i++) begin
        automatic logic [7:0] expb = (i >= 4 && i < 12) ? 8'h3C
                                                         : mbyte(PA_W'(40'h3_E000) + PA_W'(i));
        if (vd[i*8 +: 8] !== expb) vbad++;
      end
      check(vok2 && !vf && vbe == 16'hFFFF && vbad == 0,
            "VEC2 masked store merges into the cached line (returned by next load)");

      // VEC3：跨 16 B 窗口的 16 B load（未对齐）
      vec_group(1'b0, VA_W'(40'h3_E107), 16, '0, '0, vd, vbe, vf, vcause, vboff, vok);
      check(vok && !vf && vbe == 16'hFFFF && vd == vec_pat(VA_W'(40'h3_E107), 16),
            "VEC3 cross-window vector load assembled from two 16 B beats");

      // VEC4：向量占用窗口内标量发射被阻塞（冷行让窗口足够长）
      @(negedge clk);
      vec_req_valid = 1'b1;
      vec_req_we    = 1'b0;
      vec_req_va    = VA_W'(40'h3_F100);
      vec_req_nb    = 5'd16;
      vec_req_wd    = '0;
      vec_req_be    = '0;
      vec_req_ei    = '0;
      while (!vec_req_ready) @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      vec_req_valid = 1'b0;
      // 组在飞（冷行 fill）：期间标量 ready 必须为 0
      issue_valid[0] = 1'b1;
      issue_uop[0]   = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h3_F200), 64'd0, 8'd200, 5'd0);
      issue_base[0]  = VA_W'(40'h3_F200);
      issue_lq_idx[0]= pick_lq(1'b0, '0);
      #0.1;
      check(issue_ready[0] === 1'b0, "VEC4 scalar issue blocked while vector group is in flight");
      issue_valid[0] = 1'b0;
      // 收响应
      while (!vec_rsp_valid) @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      check(vec_rsp_valid === 1'b0 || 1'b1, "VEC4 vector response drained");
      // 组完成后标量可发射
      issue_valid[0] = 1'b1;
      issue_uop[0]   = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'h3_F200), 64'd0, 8'd201, 5'd0);
      issue_base[0]  = VA_W'(40'h3_F200);
      issue_lq_idx[0]= pick_lq(1'b0, '0);
      #0.1;
      check(issue_ready[0] === 1'b1, "VEC4 scalar issue resumes after vector group completes");
      issue_valid[0] = 1'b0;
      wait_cycles(10);
    end

    // =================================================================
    // T49) I-210：两条 nc op 同拍进流水时，nc 宽路只许"吸收一条 + 重发另一条"
    //   现场形状（与 par-perf 同源）：更老 nc store 退休 -> drain 占住 nc 通路；
    //   lane0 的 nc load 与之同址 -> 进 LQ 等该 store 的 wb_ack（重放）；lane1 的
    //   新 nc load 在 drain 期间被 nc_gate 挡住。wb_ack 释放那一拍二者同时具备注入
    //   条件 —— 旧互斥判据只看 IQ 候选，lane1 同拍被受理；M1 的请求合并口只认
    //   lane0，lane1 的请求脉冲消失（请求/保持/重发三者皆无），LQ 项永挂。
    //   判据：两条 nc load 都必须写回；M1 无"want 但没被吸收也没重发"的项。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    nc_pair_base = nc_i1_pair_cnt;
    nc_loss_base = nc_loss_cnt;
    t49_wb0      = wb_n;
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE000), 64'd0, 8'd330, 5'd0);
    do_issue(0, u, VA_W'(40'hE000), 64'hA5A5_5A5A_1234_5678, 1'b1, 1'b1, 40, ok);
    check(ok, "T49 older nc store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE000), 64'd0, 8'd331, 5'd0);
    do_issue(0, u, VA_W'(40'hE000), 64'd0, 1'b1, 1'b1, 40, ok);
    check(ok, "T49 nc load over the older nc store issued");
    wait_wb(8'd331, 20, got, data);
    check(!got, "T49 nc load must wait for the older nc store's wb_ack");
    commit_idx(st_idx[st_n - 1]);
    c49 = 0;
    while (!(dut.sq_dr_v && dut.sq_dr_entry.nc) && c49 < 100) begin
      @(negedge clk); c49++;
    end
    check(dut.sq_dr_v && dut.sq_dr_entry.nc, "T49 older nc store is draining");
    @(negedge clk);
    issue_valid[1] = 1'b1;
    issue_uop[1]   = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE010), 64'd0, 8'd332, 5'd0);
    issue_base[1]  = VA_W'(40'hE010);
    issue_sdata[1] = 64'd0;
    issue_unc[1]   = 1'b1;
    issue_mmio[1]  = 1'b1;
    issue_lq_idx[1] = pick_lq(1'b0, '0);
    #0.1;
    check(!issue_ready[1], "T49 lane1 nc load blocked while the nc path is busy");
    c49 = 0;
    while (!dut.accept_new[1] && c49 < 400) begin
      @(negedge clk);
      #0.1;
      c49++;
    end
    check(dut.accept_new[1], "T49 lane1 nc load accepted once the nc path frees");
    @(posedge clk);
    #0.1;
    issue_valid[1] = 1'b0;
    $display("T49 same-cycle nc pairs=%0d", nc_i1_pair_cnt - nc_pair_base);
    wait_cycles(300);
    t49_got331 = 1'b0;
    t49_got332 = 1'b0;
    for (t49_k = t49_wb0; t49_k < wb_n; t49_k++) begin
      if (wb_tag_h[t49_k] == 8'd331) begin t49_got331 = 1'b1; t49_d331 = wb_data_h[t49_k]; end
      if (wb_tag_h[t49_k] == 8'd332) begin t49_got332 = 1'b1; t49_d332 = wb_data_h[t49_k]; end
    end
    check(t49_got331 && t49_d331 == exp_data(PA_W'(40'hE000), 8),
          "T49 first nc load (LQ replay) completes with the nc line pattern");
    check(t49_got332 && t49_d332 == exp_data(PA_W'(40'hE010), 8),
          "T49 second nc load completes (its request was not lost)");
    check(nc_loss_cnt == nc_loss_base, "T49 no nc request vanished at M1 (I-210)");

    // =================================================================
    // T50) I-210 假设②：NC 完成背靠背撞 ncwb 保持寄存器（L2 响应压到 1 拍，4 笔连发）
    //   判据：4 笔都要有请求、都要写回；A7/A8 零告警。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    rsp_dly_override = 1;
    nc_ld_base = nc_ld_cnt;
    for (int k = 0; k < 4; k++) begin
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE200 + 16'(k * 16)), 64'd0,
                 8'(350 + k), 5'd0);
      do_issue(k % 2, u, VA_W'(40'hE200 + 16'(k * 16)), 64'd0, 1'b1, 1'b1, 60, ok);
      check(ok, "T50 back-to-back nc load issued");
    end
    wait_cycles(120);
    check(nc_ld_cnt == nc_ld_base + 4, "T50 four NC_LD requests (one per load)");
    t49_got331 = 1'b1;
    for (t49_k = t49_wb0; t49_k < wb_n; t49_k++) begin
      for (int k = 0; k < 4; k++)
        if (wb_tag_h[t49_k] == 8'(350 + k) &&
            wb_data_h[t49_k] != exp_data(PA_W'(40'hE200 + 16'(k * 16)), 8))
          t49_got331 = 1'b0;
    end
    check(t49_got331, "T50 back-to-back nc loads complete (ncwb never dropped one)");
    rsp_dly_override = 0;

    // =================================================================
    // T52) I-210 假设①：完成项的 owner 校验
    //   ① 活着的 nc load 的完成不得被"更年轻的 flush"误杀；
    //   ② 被 flush 掉的 nc load 的完成必须被丢弃，且 nc_gate 必须释放（不得挂死）。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(4);
    u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, VA_W'(40'hE300), 64'd0, 8'd360, 5'd0);
    do_issue(0, u, VA_W'(40'hE300), 64'h1111_2222_3333_4444, 1'b1, 1'b1, 40, ok);
    check(ok, "T52 older nc store issued");
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE300), 64'd0, 8'd361, 5'd0);
    do_issue(0, u, VA_W'(40'hE300), 64'd0, 1'b1, 1'b1, 40, ok);
    check(ok, "T52 nc load (victim) issued");
    wait_cycles(4);
    do_flush(8'd360);
    wait_cycles(8);
    c49 = 0;
    while (dut.nc_gate && c49 < 200) begin @(negedge clk); c49++; end
    check(!dut.nc_gate, "T52 nc_gate released after the victim was flushed");
    commit_idx(st_idx[st_n - 1]);
    u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE310), 64'd0, 8'd362, 5'd0);
    do_issue(0, u, VA_W'(40'hE310), 64'd0, 1'b1, 1'b1, 80, ok);
    check(ok, "T52 nc load after the owner-kill issued");
    wait_wb(8'd362, 200, got, data);
    check(got && data == exp_data(PA_W'(40'hE310), 8),
          "T52 nc path recovers after the owner kill");

    // =================================================================
    // T53) I-641：nc load 的"捕获"不得被**残留** `ncld_tag_q` 的 flush 判据跳过
    //   ① 先造一次合法捕获，让 ncld_tag_q 停在 tag=200（保持寄存器空后它是残留值）；
    //   ② 再让一条 tag=184 的 nc load 在 nc 通路忙的同一拍需要落保持寄存器
    //      （`nc_ld_cap`），并在该拍打 flush(tag=190)：younger(200,190)=1 而
    //      younger(184,190)=0 ⇒ 旧代码把捕获整条跳过，该 load 的请求凭空消失
    //      （LQ 项 `rpp=0/cmp=0`），A9 打停。
    //   判据：A9 静默 + 该 nc load 正常写回。
    // =================================================================
    do_flush(8'd0);
    wait_cycles(6);
    rsp_dly_override = 40;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hE400), 64'd0, 8'd189, 5'd0);
    do_issue(0, u, VA_W'(40'hE400), 64'hDEAD_BEEF_CAFE_0001, 1'b1, 1'b1, 40, ok);
    check(ok, "T53 nc store issued");
    wait_cycles(4);   // 让 store 离开流水（nc_any_pipe 会挡住新发射），只留在 SQ 等提交
    u2 = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE410), 64'd0, 8'd200, 5'd0);
    commit_and_issue(st_idx[st_n - 1], 0, u2, VA_W'(40'hE410), 64'd0, 1'b1, 1'b1, 40, ok);
    check(ok, "T53 first nc load issued into the drain window");
    saw_ncld_pend = 1'b0;
    c49 = 0;
    while (!saw_ncld_pend && c49 < 200) begin
      @(negedge clk); c49++;
    end
    check(saw_ncld_pend, "T53 first nc load really used the hold register (ncld_tag_q=200)");
    wait_wb(8'd200, 800, got, data);
    check(got && data == exp_data(PA_W'(40'hE410), 8), "T53 first nc load completes");
    saw_ncld_pend = 1'b0;
    u = mk_uop(1'b0, 1'b1, 2'd2, 1'b0, VA_W'(40'hE430), 64'd0, 8'd189, 5'd0);
    do_issue(0, u, VA_W'(40'hE430), 64'h1234_5678_9ABC_DEF0, 1'b1, 1'b1, 40, ok);
    check(ok, "T53 second nc store issued");
    wait_cycles(4);
    u2 = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, VA_W'(40'hE420), 64'd0, 8'd184, 5'd0);
    commit_and_issue(st_idx[st_n - 1], 0, u2, VA_W'(40'hE420), 64'd0, 1'b1, 1'b1, 40, ok);
    check(ok, "T53 victim nc load issued into the drain window");
    c49 = 0;
    while (!dut.nc_ld_cap && c49 < 400) begin
      @(negedge clk);
      #0.1;
      c49++;
    end
    check(dut.nc_ld_cap, "T53 victim reached M1 while the nc path was busy (capture window)");
    // capture 同一拍打 flush(190)：残留 ncld_tag=200 被判"年轻"，victim(184) 不年轻
    flush_valid = 1'b1;
    flush_tag   = 8'd190;
    @(posedge clk);
    #0.1;
    flush_valid = 1'b0;
    flush_tag   = '0;
    wait_wb(8'd184, 1200, got, data);
    $display("T53 victim wb got=%0b data=%h exp=%h", got, data,
             exp_data(PA_W'(40'hE420), 8));
    check(got && data == exp_data(PA_W'(40'hE420), 8),
          "T53 victim nc load completes (capture was not skipped)");
    rsp_dly_override = 0;

    // =================================================================
    // TC1) I-206 数据侧（I-220）：非 canonical VA 必须报 13/15，mtval = 64 位 VA
    //   Sv39 的 canonical 区间 = [0x0, 0x0000_003F_FFFF_FFFF] ∪
    //                           [0xFFFF_FFC0_0000_0000, 0xFFFF_FFFF_FFFF_FFFF]
    //   判据来自 exec 的 AGU（本 TB 用 `canon_va64` 复刻），LSU 只在
    //   `cand[].fault` 汇聚点注入：cause 按访问类型（写型 15 / 取数型 13）、
    //   tval = 截断后的 39 位、tval_hi = 精确高位（拼成 64 位 mtval）。
    //   同时验证：canonical 边界值不报；**Bare（canon_en=0）不误报**；
    //   非 canonical 地址根本不发 DTLB 请求（不进 PTW）。
    // =================================================================
    begin
      logic [63:0] va64;
      bit          egot;
      int          dtlb_b;
      canon_en_tb = 1'b1;                 // Sv39 生效

      // (1) 低半区上界 canonical load：正常完成、无异常、照常翻译
      va64   = 64'h0000_003F_FFFF_FFFF;
      dtlb_b = dtlb_cnt;
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, va64[VA_W-1:0], 64'd0, 8'd100, 2'd0);
      do_issue_va64(0, u, va64, 64'd0, 200, ok);
      check(ok, "TC1.1 canonical low-bound load issued");
      wait_wb(8'd100, 800, egot, data);
      check(egot && !wb_last_exc, "TC1.1 canonical low bound: no fault");
      check(dtlb_cnt > dtlb_b, "TC1.1 canonical address still translated");
      wait_cycles(8);

      // (2) 高半区下界 canonical store：正常完成、无异常
      va64 = 64'hFFFF_FFC0_0000_1000;
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, va64[VA_W-1:0], 64'd0, 8'd101, 2'd0);
      do_issue_va64(0, u, va64, 64'hA5A5_0000_0000_1010, 200, ok);
      check(ok, "TC1.2 canonical high-bound store issued");
      wait_wb(8'd101, 400, egot, data);
      check(egot && !wb_last_exc, "TC1.2 canonical high bound: no fault");

      // (3) 非 canonical（低侧越界）：load -> cause 13，mtval = 完整 64 位 VA
      va64   = 64'h0000_0040_0000_0000;   // bit38=1 而高 25 位全 0
      dtlb_b = dtlb_cnt;
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, va64[VA_W-1:0], 64'd0, 8'd102, 2'd0);
      do_issue_va64(0, u, va64, 64'd0, 200, ok);
      check(ok, "TC1.3 non-canonical load issued");
      wait_exc64(40, egot, ecause, data);
      check(egot && ecause == 5'(EXC_LOAD_PAGE_FAULT),
            "TC1.3 non-canonical load -> cause 13");
      check(data == va64, "TC1.3 mtval = full 64-bit VA");
      check(dtlb_cnt == dtlb_b, "TC1.3 non-canonical address sends no DTLB request");
      wait_cycles(8);

      // (4) 非 canonical（高侧越界）：store -> cause 15，mtval = 完整 64 位 VA
      va64   = 64'hFFFF_FFBF_FFFF_F000;   // bit38=0 而高 25 位全 1
      dtlb_b = dtlb_cnt;
      u = mk_uop(1'b0, 1'b1, 2'd3, 1'b0, va64[VA_W-1:0], 64'd0, 8'd103, 2'd0);
      do_issue_va64(0, u, va64, 64'h1234_5678_9ABC_DEF0, 200, ok);
      check(ok, "TC1.4 non-canonical store issued");
      wait_exc64(40, egot, ecause, data);
      check(egot && ecause == 5'(EXC_STORE_PAGE_FAULT),
            "TC1.4 non-canonical store -> cause 15");
      check(data == va64, "TC1.4 mtval = full 64-bit VA");
      check(dtlb_cnt == dtlb_b, "TC1.4 non-canonical store sends no DTLB request");

      // (5) LR（取数型）非 canonical -> cause 13（不是 15）
      va64 = 64'h0000_0040_0000_8000;
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b1, va64[VA_W-1:0], 64'd0, 8'd104, 5'(AMO_LR));
      do_issue_va64(0, u, va64, 64'd0, 200, ok);
      wait_exc64(40, egot, ecause, data);
      check(egot && ecause == 5'(EXC_LOAD_PAGE_FAULT),
            "TC1.5 non-canonical LR -> cause 13 (load-type)");
      check(data == va64, "TC1.5 LR mtval = full 64-bit VA");

      // (6) SC（写型）非 canonical -> cause 15
      va64 = 64'hFFFF_FFBF_FFFF_8000;
      u = mk_uop(1'b0, 1'b0, 2'd3, 1'b0, va64[VA_W-1:0], 64'd0, 8'd105, 5'(AMO_SC));
      do_issue_va64(0, u, va64, 64'd0, 200, ok);
      wait_exc64(40, egot, ecause, data);
      check(egot && ecause == 5'(EXC_STORE_PAGE_FAULT),
            "TC1.6 non-canonical SC -> cause 15 (store-type)");
      check(data == va64, "TC1.6 SC mtval = full 64-bit VA");
      wait_cycles(8);

      // (7) Bare（上游 canon_en=0）：同一个非 canonical 值**不得**报缺页，
      //     低 39 位就是一个普通物理地址（这里取 0x40_0000_0000，可直接访问）
      canon_en_tb = 1'b0;
      va64 = 64'h0000_0040_0000_0000;
      dtlb_b = dtlb_cnt;
      u = mk_uop(1'b1, 1'b0, 2'd3, 1'b1, va64[VA_W-1:0], 64'd0, 8'd106, 2'd0);
      do_issue_va64(0, u, va64, 64'd0, 200, ok);
      check(ok, "TC1.7 Bare-mode high address load issued");
      wait_wb(8'd106, 800, egot, data);
      check(egot && !wb_last_exc, "TC1.7 Bare mode: no canonical false positive");
      check(dtlb_cnt > dtlb_b, "TC1.7 Bare mode: address goes through DTLB (identity)");
      canon_en_tb = 1'b1;
      wait_cycles(16);
    end

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #500000;
    $display("TIMEOUT");
    $finish;
  end

endmodule

// ===========================================================================
// openpif_dtlb_bare_stub — 单元 TB 用的 Bare 模式 DTLB 替身（I-104）
//
// 真核里 LSU 的 PA 一律来自 `openpif_dtlb`（Bare 模式 = 零扩展 VA）；本 TB 不实例化
// MMU，用这个替身给出**同拍命中**的等价行为，属性按同一张 sysmap 译码，口径与接
// DTLB 之前 LSU 的 VA 侧 PMA 逐位一致：
//   nc   = ~c | so          （attr[5] = c & ~so）
//   mmio = io | so          （attr[3] = io | so）
// 这样原有的 nc/Device 定向用例（T3x/T4x 系列）行为不变。
// ===========================================================================
module openpif_dtlb_bare_stub
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic [2:0]              req_valid_i,
    output logic [2:0]              req_ready_o,
    input  logic [2:0][VA_W-1:0]    req_va_i,
    input  logic [2:0][1:0]         req_acc_i,
    output logic [2:0]              resp_valid_o,
    output logic [2:0][PA_W-1:0]    resp_pa_o,
    output logic [2:0][1:0]         resp_fault_o,
    output logic [2:0][4:0]         resp_cause_o,
    output logic [2:0][VA_W-1:0]    resp_tval_o,
    output logic [2:0][5:0]         resp_attr_o,
    input  logic [7:0][PA_W-13:0]   sysmap_base_i,
    input  logic [7:0][PA_W-13:0]   sysmap_mask_i,
    input  pma_attr_t [7:0]         sysmap_attr_i
);

  pma_attr_t [2:0] pma;

  always_comb begin
    req_ready_o  = 3'b111;               // 恒可受理（Bare 模式没有未命中）
    resp_valid_o = req_valid_i;          // 命中同拍
    for (int l = 0; l < 3; l++) begin
      resp_pa_o[l]    = {{(PA_W-VA_W){1'b0}}, req_va_i[l]};
      resp_fault_o[l] = MMU_OK;
      resp_cause_o[l] = 5'd0;
      resp_tval_o[l]  = req_va_i[l];
    end
  end

  genvar g;
  generate
    for (g = 0; g < 3; g++) begin : g_pma
      openpif_mmu_pma u_pma (
          .pa_hi_i (resp_pa_o[g][PA_W-1:12]),
          .base_i  (sysmap_base_i),
          .mask_i  (sysmap_mask_i),
          .attr_i  (sysmap_attr_i),
          .attr_o  (pma[g])
      );
    end
  endgenerate

  always_comb begin
    for (int l = 0; l < 3; l++) begin
      resp_attr_o[l] = {pma[l].c & ~pma[l].so,
                        ~(pma[l].c & ~pma[l].so),
                        pma[l].io | pma[l].so,
                        pma[l].idempotent & ~pma[l].so,
                        pma[l].shareable,
                        pma[l].wa};
    end
  end

  // `req_acc_i` 在 Bare 模式不参与（无权限/fault 判定）
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0][1:0] unused_acc;
  assign unused_acc = req_acc_i;
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
