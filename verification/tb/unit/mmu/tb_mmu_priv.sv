// tb_mmu_priv.sv — MMU 翻译使能的特权级门控（M 态不翻译 / MPRV 仍翻译）
//
// 动机（m2_mtval / m3_mprv 实测）
//   原实现 `translate_en = (satp.MODE≠Bare)` 没有特权限定 ⇒ M 态一写 satp，取指
//   就被推进 page walk。而 M 态的取指/访存**不查页表**（只有 PMA/PMP），legacy
//   用例的代码页根本没有对应的页表项 ⇒ 走查读到 0 ⇒ page fault 死循环。
//   架构判据：`translate_en = satp.MODE≠Bare && eff_priv≠M`，
//   `eff_priv = MPRV ? MPP : prv`（MPRV 只作用于数据侧）。
//
// 覆盖（每条都是变异敏感：去掉 `!=M` 判定必红）
//   A  M + Bare          ：ITLB/DTLB 都直通（pa == va，无缺失）
//   B  M + Sv39          ：同一 VA 仍直通（**这是本 TB 的核心判据**）
//   C  M + MPRV + MPP=S  ：DTLB 走查并翻译到 PA（→ 0x8000_1234）
//   D  S + Sv39          ：ITLB 走查并翻译到同一 PA（证明门控只挡 M）
//
// 时钟/复位：TB 自持时钟；PTE 内存模型 2 拍读（8 B 粒度，AMO.OR 原子读改写）。
`timescale 1ns/1ps
module tb_mmu_priv;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 0;
  logic rst_n = 0;
  always #1 clk = ~clk;

  // ---- 配置 -------------------------------------------------------------
  logic                  sysmap_wr;   // I-330：未用，置 0
  logic [3:0]            satp_mode;
  logic [15:0]           satp_asid;
  logic [MMU_PPN_W-1:0]  satp_ppn;
  logic                  satp_wr;
  logic [1:0]            priv;
  logic                  sum, mxr, mprv;
  logic [1:0]            mpp;
  logic                  adue, pbmte;
  logic [2:0]            pmp_perm;
  logic [7:0][PA_W-13:0] sys_base, sys_mask;
  pma_attr_t [7:0]       sys_attr;

  // ---- ITLB / DTLB ------------------------------------------------------
  logic             itlb_req_valid;
  logic [VA_W-1:0]  itlb_req_va;
  logic             itlb_req_ready, itlb_resp_valid;
  logic [PPN_W-1:0] itlb_resp_ppn;
  logic [2:0]       itlb_resp_perm;
  logic [1:0]       itlb_resp_fault;
  logic [5:0]       itlb_resp_attr;
  logic [4:0]       itlb_resp_cause;

  logic [2:0]           dtlb_req_valid;
  logic [2:0]           dtlb_req_ready;
  logic [2:0][VA_W-1:0] dtlb_req_va;
  logic [2:0][1:0]      dtlb_req_acc;
  logic [2:0]           dtlb_resp_valid;
  logic [2:0][PA_W-1:0] dtlb_resp_pa;
  logic [2:0][2:0]      dtlb_resp_perm;
  logic [2:0][1:0]      dtlb_resp_fault;
  logic [2:0][4:0]      dtlb_resp_cause;
  logic [2:0][VA_W-1:0] dtlb_resp_tval;
  logic [2:0][5:0]      dtlb_resp_attr;

  logic             sfence_valid, sfence_ready, sfence_done, sfence_busy;
  logic [VA_W-1:0]  sfence_va;
  logic [15:0]      sfence_asid;
  logic             ptw_req_valid, ptw_req_ready, ptw_req_amo;
  logic [PA_W-1:0]  ptw_req_pa;
  logic [63:0]      ptw_req_wdata;
  logic             ptw_rsp_valid, ptw_rsp_err;
  logic [63:0]      ptw_rsp_data;
  logic             evt_itlb_miss, evt_dtlb_miss, evt_l2tlb_miss, evt_ptw_busy;
  logic             tlb_busy, parity_err;

  openpif_mmu_top dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .i_satp_mode      (satp_mode),
      .i_satp_asid      (satp_asid),
      .i_satp_ppn       (satp_ppn),
      .i_satp_wr        (satp_wr),
      .i_priv           (priv),
      .i_mstatus_sum    (sum),
      .i_mstatus_mxr    (mxr),
      .i_mstatus_mprv   (mprv),
      .i_mstatus_mpp    (mpp),
      .i_menvcfg_adue   (adue),
      .i_menvcfg_pbmte  (pbmte),
      .i_pmp_perm       (pmp_perm),
      .i_sysmap_base    (sys_base),
      .i_sysmap_mask    (sys_mask),
      .i_sysmap_attr    (sys_attr),
      .itlb_req_valid_i (itlb_req_valid),
      .itlb_req_va_i    (itlb_req_va),
      .itlb_req_ready_o (itlb_req_ready),
      .itlb_resp_valid_o(itlb_resp_valid),
      .itlb_resp_ppn_o  (itlb_resp_ppn),
      .itlb_resp_perm_o (itlb_resp_perm),
      .itlb_resp_fault_o(itlb_resp_fault),
      .itlb_resp_attr_o (itlb_resp_attr),
      .itlb_resp_cause_o(itlb_resp_cause),
      .dtlb_req_valid_i (dtlb_req_valid),
      .dtlb_req_ready_o (dtlb_req_ready),
      .dtlb_req_va_i    (dtlb_req_va),
      .dtlb_req_acc_i   (dtlb_req_acc),
      .dtlb_resp_valid_o(dtlb_resp_valid),
      .dtlb_resp_pa_o   (dtlb_resp_pa),
      .dtlb_resp_perm_o (dtlb_resp_perm),
      .dtlb_resp_fault_o(dtlb_resp_fault),
      .dtlb_resp_cause_o(dtlb_resp_cause),
      .dtlb_resp_tval_o (dtlb_resp_tval),
      .dtlb_resp_attr_o (dtlb_resp_attr),
      .sfence_valid_i   (sfence_valid),
      .sfence_ready_o   (sfence_ready),
      .sfence_va_i      (sfence_va),
      .sfence_asid_i    (sfence_asid),
      .sfence_done_o    (sfence_done),
      .sfence_busy_o    (sfence_busy),
      .i_sq_quiet       (1'b1),   // 单元 TB：不建模 SQ，视作已排空
      .i_sysmap_wr      (sysmap_wr),
      .ptw_req_valid_o  (ptw_req_valid),
      .ptw_req_ready_i  (ptw_req_ready),
      .ptw_req_pa_o     (ptw_req_pa),
      .ptw_req_amo_o    (ptw_req_amo),
      .ptw_req_wdata_o  (ptw_req_wdata),
      .ptw_rsp_valid_i  (ptw_rsp_valid),
      .ptw_rsp_data_i   (ptw_rsp_data),
      .ptw_rsp_err_i    (ptw_rsp_err),
      .evt_itlb_miss_o  (evt_itlb_miss),
      .evt_dtlb_miss_o  (evt_dtlb_miss),
      .evt_l2tlb_miss_o (evt_l2tlb_miss),
      .evt_ptw_busy_o   (evt_ptw_busy),
      .tlb_busy_o       (tlb_busy),
      .parity_err_o     (parity_err)
  );

  // ---- PTE 内存模型（8 B 粒度、2 拍读、AMO.OR）---------------------------
  logic [63:0]     ptmem [0:4095];
  logic            pend_q, amo_q;
  logic [PA_W-1:0] pa_q;
  logic [63:0]     mask_q;
  logic            rsp_v_q;
  int              pte_reads;

  assign ptw_req_ready = !pend_q && !rsp_v_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pend_q <= 1'b0; amo_q <= 1'b0; pa_q <= '0; mask_q <= '0;
      rsp_v_q <= 1'b0; pte_reads <= 0;
    end else begin
      rsp_v_q <= pend_q;
      if (ptw_req_valid && ptw_req_ready) begin
        pend_q   <= 1'b1;
        amo_q    <= ptw_req_amo;
        pa_q     <= ptw_req_pa;
        mask_q   <= ptw_req_wdata;
        pte_reads <= pte_reads + 1;
      end else if (pend_q) begin
        pend_q <= 1'b0;
        if (amo_q) ptmem[pa_q[14:3]] <= ptmem[pa_q[14:3]] | mask_q;
      end
    end
  end

  assign ptw_rsp_valid = rsp_v_q;
  assign ptw_rsp_data  = ptmem[pa_q[14:3]];
  assign ptw_rsp_err   = 1'b0;

  // ---- 激励辅助 ----------------------------------------------------------
  localparam logic [VA_W-1:0] VA_T   = 39'h4000_1234;   // VPN2=1、VPN1=0、VPN0=0x001
  localparam logic [MMU_PPN_W-1:0] LEAF_PPN = 28'h8_0000;  // 1 GB 叶：VA 0x4000_0000 → PA 0x8000_0000
  localparam logic [VA_W-1:0] PA_EXP = 39'h8000_1234;
  localparam logic [MMU_PPN_W-1:0] ROOT_PPN = 28'h1;       // 根页表 PA = 0x1000

  function automatic logic [63:0] mk_pte(input logic [MMU_PPN_W-1:0] ppn);
    logic [63:0] p;
    p = 64'd0;
    p[0] = 1'b1;                        // V
    p[1] = 1'b1;                        // R
    p[2] = 1'b1;                        // W
    p[3] = 1'b1;                        // X
    p[6] = 1'b1;                        // A
    p[7] = 1'b1;                        // D
    p[MMU_PPN_W+9:10] = ppn;
    return p;
  endfunction

  task automatic defaults();
    satp_mode = MMU_MODE_BARE;
    satp_asid = 16'd0;
    satp_ppn  = ROOT_PPN;
    satp_wr   = 1'b0;
    priv      = MMU_PRIV_M;
    sum = 1'b0; mxr = 1'b0; mprv = 1'b0; mpp = MMU_PRIV_U;
    adue = 1'b0; pbmte = 1'b0;
    pmp_perm = 3'b111;
    for (int i = 0; i < 8; i++) begin
      sys_base[i] = '0; sys_mask[i] = '1; sys_attr[i] = '0;
    end
    sys_attr[0].c          = 1'b1;   // cacheable
    sys_attr[0].idempotent = 1'b1;
    // RTL-GAP-A：ITLB 的取指权限现在并入 PMA 的 `x`（Device/IO 段 = x0 ⇒ cause 1）。
    // 本 TB 测的是 PTE/PMP/特权的取指权限，所用地址都在「可执行存储」上 ⇒ 段 0 必须
    // 声成可执行（r/w 一并给，模拟 DRAM），否则每条 ITLB 检查都会被 PMA 判 access fault。
    sys_attr[0].x          = 1'b1;
    sys_attr[0].r          = 1'b1;
    sys_attr[0].w          = 1'b1;
    itlb_req_valid = 1'b0; itlb_req_va = '0;
    dtlb_req_valid = '0; dtlb_req_va = '0; dtlb_req_acc = '0;
    sfence_valid = 1'b0; sfence_va = '0; sfence_asid = 16'd0;
  endtask

  // ITLB 缺失事件计数（走查会先拉 miss 事件，再看 resp）
  int n_itlb_miss, n_dtlb_miss;
  always_ff @(posedge clk) begin
    if (!rst_n) begin n_itlb_miss <= 0; n_dtlb_miss <= 0; end
    else begin
      if (evt_itlb_miss) n_itlb_miss <= n_itlb_miss + 1;
      if (evt_dtlb_miss) n_dtlb_miss <= n_dtlb_miss + 1;
    end
  end

  // 一次 ITLB 查询：等响应，返回 PA（PPN<<12 | va[11:0]）
  task automatic itlb_lookup(input logic [VA_W-1:0] va,
                             output logic [PA_W-1:0] pa,
                             output logic [1:0] fault,
                             output bit missed);
    int guard;
    int miss_before;
    pa = '0; fault = 2'd0;
    miss_before = n_itlb_miss;
    @(negedge clk);
    itlb_req_va    = va;
    itlb_req_valid = 1'b1;
    guard = 0;
    while (!itlb_req_ready && guard < 200) begin
      @(negedge clk); guard++;
    end
    @(negedge clk);
    itlb_req_valid = 1'b0;
    guard = 0;
    while (!itlb_resp_valid && guard < 200) begin
      @(negedge clk); guard++;
    end
    pa     = {itlb_resp_ppn, va[11:0]};
    fault  = itlb_resp_fault;
    missed = (n_itlb_miss != miss_before);
    @(negedge clk);
  endtask

  task automatic dtlb_lookup0(input logic [VA_W-1:0] va, input logic [1:0] acc,
                              output logic [PA_W-1:0] pa,
                              output logic [1:0] fault);
    int guard;
    pa = '0; fault = 2'd0;
    @(negedge clk);
    dtlb_req_va[0]    = va;
    dtlb_req_acc[0]   = acc;
    dtlb_req_valid[0] = 1'b1;
    guard = 0;
    while (!dtlb_req_ready[0] && guard < 200) begin
      @(negedge clk); guard++;
    end
    @(negedge clk);
    dtlb_req_valid[0] = 1'b0;
    guard = 0;
    while (!dtlb_resp_valid[0] && guard < 200) begin
      @(negedge clk); guard++;
    end
    pa    = dtlb_resp_pa[0];
    fault = dtlb_resp_fault[0];
    @(negedge clk);
  endtask

  logic [PA_W-1:0] pa;
  logic [1:0]      flt;
  bit              missed;

  initial begin
    checks = 0; errors = 0;
    defaults();
    // 根页表：VA 的 VPN2=1 ⇒ 第 1 项（偏移 8 B）
    for (int i = 0; i < 4096; i++) ptmem[i] = 64'd0;
    ptmem[(ROOT_PPN << 12 | 8) >> 3] = mk_pte(LEAF_PPN);

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // =====================================================================
    // A) M + Bare：直通（pa == va），无缺失
    // =====================================================================
    chk(evt_itlb_miss === 1'b0 && evt_dtlb_miss === 1'b0, "A: idle before any request");
    itlb_lookup(VA_T, pa, flt, missed);
    chk(pa == VA_T, "A: M+Bare ITLB passthrough (pa == va)");
    chk(flt == MMU_OK, "A: M+Bare ITLB no fault");
    chk(!missed, "A: M+Bare ITLB no walk");
    chk(pte_reads == 0, "A: M+Bare never touches the page table");

    dtlb_lookup0(VA_T, MMU_ACC_LOAD, pa, flt);
    chk(pa == VA_T, "A: M+Bare DTLB passthrough (pa == va)");
    chk(flt == MMU_OK, "A: M+Bare DTLB no fault");
    chk(pte_reads == 0, "A: M+Bare DTLB never touches the page table");

    // =====================================================================
    // B) M + Sv39：**仍直通**（核心判据；去掉 `priv != M` 判定此条必红）
    // =====================================================================
    @(negedge clk);
    satp_mode = MMU_MODE_SV39;
    satp_wr   = 1'b1;
    @(negedge clk);
    satp_wr   = 1'b0;
    repeat (4) @(negedge clk);           // 等 satp 全表失效排空

    itlb_lookup(VA_T, pa, flt, missed);
    chk(pa == VA_T, "B: M+Sv39 ITLB must NOT translate (pa == va)");
    chk(flt == MMU_OK, "B: M+Sv39 ITLB no fault");
    chk(!missed, "B: M+Sv39 ITLB must not start a walk");
    dtlb_lookup0(VA_T, MMU_ACC_LOAD, pa, flt);
    chk(pa == VA_T, "B: M+Sv39 DTLB must NOT translate (pa == va)");
    chk(pte_reads == 0, "B: M+Sv39 no page-table read at all");

    // =====================================================================
    // C) M + MPRV=1 + MPP=S：数据侧仍翻译（MPRV 语义），取指不受影响
    // =====================================================================
    @(negedge clk);
    mprv = 1'b1; mpp = MMU_PRIV_S;
    itlb_lookup(VA_T, pa, flt, missed);
    chk(pa == VA_T, "C: MPRV must not affect instruction fetch (no translation)");
    chk(!missed, "C: MPRV fetch must not walk");

    dtlb_lookup0(VA_T, MMU_ACC_LOAD, pa, flt);
    chk(pa == PA_EXP, "C: M+MPRV(MPP=S) data access translates to leaf PPN");
    chk(flt == MMU_OK, "C: MPRV translated access has no fault");
    chk(pte_reads > 0, "C: MPRV data access walked the page table");

    // =====================================================================
    // D) S + Sv39：取指翻译生效（门控只挡 M，不挡 S/U）
    // =====================================================================
    @(negedge clk);
    mprv = 1'b0; mpp = MMU_PRIV_U;
    priv = MMU_PRIV_S;
    @(negedge clk);
    itlb_lookup(VA_T, pa, flt, missed);
    chk(pa == PA_EXP, "D: S+Sv39 ITLB translates to leaf PPN");
    chk(flt == MMU_OK, "D: S+Sv39 ITLB no fault (RWX leaf)");

    // =====================================================================
    // E) U + Sv39：同样翻译（perm 无 U 位 ⇒ 取指 access fault，但 PA 已翻译）
    // =====================================================================
    @(negedge clk);
    priv = MMU_PRIV_U;
    @(negedge clk);
    itlb_lookup(VA_T, pa, flt, missed);
    chk(pa == PA_EXP, "E: U+Sv39 still translates (translation != permission)");
    // U 位是 PTE 权限的一部分：U 模式访问非 U 页 ⇒ **page fault**（cause 12），
    // 不是 access fault（PMP 拒绝才是 1）。
    chk(flt == MMU_PAGE, "E: U+Sv39 fetch denied by missing U bit (page fault)");
    chk(itlb_resp_cause == 5'd12, "E: U+Sv39 U-bit violation reports cause 12");

    if (errors == 0)
      $display("TB tb_mmu_priv: PASS %0d, FAIL 0", checks);
    else
      $display("TB tb_mmu_priv: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    sysmap_wr = 1'b0;   // I-330：单元 TB 不测 sysmap 重写 flush
  end

endmodule
