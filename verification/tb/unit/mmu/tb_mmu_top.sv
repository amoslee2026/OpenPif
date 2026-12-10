// tb_mmu_top.sv — MMU 顶层集成 TB（uTLB → L2 TLB → PTW 两级填充 + 失效序列）
//
// 覆盖
//   - ITLB/DTLB 缺失 -> L2 缺失 -> PTW 走查（3/2/1 次 PTE 读）-> 同时填 L2 与 uTLB；
//   - 已填项再访问：uTLB 命中 0 拍；另一个 uTLB 缺同一 VA -> L2 命中（0 次 PTE 读）；
//   - DTLB 优先于 ITLB（同拍两个缺失，DTLB 先得到响应）；
//   - A/D 硬件置位经顶层写回 PTE 内存（AMO.OR 一次，内存字可观测）；
//   - 走查失败经顶层定向回送（cause 12/13/15 + tval）；
//   - `sfence.vma`：入队 -> 排空 -> 清 uTLB/L2 -> done 脉冲；期间请求不被接受；
//   - 写 `satp`：全表失效；`satp.MODE=0`：直通（pa=va，无缺失）；sfence 扫描在途
//     时到达的 `satp` 写不得丢失（B-19：换根后必须重新走查，旧翻译不可命中）；
//   - 超级页：2 MB（2 次读）与 1 GB（1 次读）填充后同页内其它 VA 直接命中。
//
// 判据：打印 "PASS n, FAIL m"（run.sh 解析）。
`timescale 1ns/1ps
module tb_mmu_top;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int n_path = 0, n_prio = 0, n_ad = 0, n_fault = 0, n_flush = 0, n_bare = 0;
  int n_str = 0;   // I-330 跨段超级页定向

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

  // ---- 配置 ---------------------------------------------------------------
  logic [3:0]            satp_mode;
  logic [15:0]           satp_asid;
  logic [MMU_PPN_W-1:0]  satp_ppn;
  logic                  satp_wr;
  logic                  sysmap_wr;   // I-330 护栏 1：sysmap 重写 → 全 TLB flush
  logic [1:0]            priv;
  logic                  sum, mxr, mprv;
  logic [1:0]            mpp;
  logic                  adue, pbmte;
  logic [2:0]            pmp_perm;
  logic [7:0][PA_W-13:0] sys_base, sys_mask;
  pma_attr_t [7:0]       sys_attr;

  // ---- ITLB ---------------------------------------------------------------
  logic             itlb_req_valid;
  logic [VA_W-1:0]  itlb_req_va;
  logic             itlb_req_ready;
  logic             itlb_resp_valid;
  logic [PPN_W-1:0] itlb_resp_ppn;
  logic [2:0]       itlb_resp_perm;
  logic [1:0]       itlb_resp_fault;
  logic [5:0]       itlb_resp_attr;
  logic [4:0]       itlb_resp_cause;

  // ---- DTLB ---------------------------------------------------------------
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

  // ---- sfence / PTE 口 ----------------------------------------------------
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

  // ---- PTE 内存模型（读 2 拍；AMO.OR 原子读改写）--------------------------
  logic [63:0] ptmem [0:65535];
  logic        pend_q, amo_q;
  logic [PA_W-1:0] pa_q;
  logic [63:0] mask_q;
  logic [1:0]  cnt_q;
  logic [63:0] rsp_data_q;
  logic        rsp_valid_q;
  int          reads;
  int          amos;
  bit          err_inject;

  assign ptw_req_ready = !pend_q && !ptw_rsp_valid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pend_q <= 1'b0; amo_q <= 1'b0; pa_q <= '0; mask_q <= '0;
      cnt_q <= '0; rsp_data_q <= '0; rsp_valid_q <= 1'b0;
      reads <= 0; amos <= 0;
    end else begin
      rsp_valid_q <= pend_q && (cnt_q == 2'd0);
      if (ptw_req_valid && ptw_req_ready) begin
        pend_q <= 1'b1;
        amo_q  <= ptw_req_amo;
        pa_q   <= ptw_req_pa;
        mask_q <= ptw_req_wdata;
        cnt_q  <= 2'd1;
        reads  <= reads + 1;
        if (ptw_req_amo) amos <= amos + 1;
      end else if (pend_q) begin
        if (cnt_q == 2'd0) begin
          rsp_data_q <= ptmem[pa_q[15:0]];
          if (amo_q) ptmem[pa_q[15:0]] <= ptmem[pa_q[15:0]] | mask_q;
          pend_q <= 1'b0;
        end else begin
          cnt_q <= cnt_q - 2'd1;
        end
      end
    end
  end

  assign ptw_rsp_valid = rsp_valid_q;
  assign ptw_rsp_data  = rsp_data_q;
  assign ptw_rsp_err   = err_inject && rsp_valid_q;

  // ---- PTE 构造 -----------------------------------------------------------
  function automatic logic [63:0] mk_pte(input logic [MMU_PPN_W-1:0] ppn,
                                         input bit r, input bit w, input bit x,
                                         input bit u, input bit g,
                                         input bit a, input bit d,
                                         input logic [1:0] pbmt, input bit napot,
                                         input bit v);
    logic [63:0] p;
    p = 64'd0;
    p[0] = v; p[1] = r; p[2] = w; p[3] = x; p[4] = u; p[5] = g; p[6] = a; p[7] = d;
    p[53:10] = {{(44-MMU_PPN_W){1'b0}}, ppn};
    p[62:61] = pbmt;
    p[63] = napot;
    return p;
  endfunction

  task automatic wr_pte(input logic [PA_W-1:0] pa, input logic [63:0] d);
    ptmem[pa[15:0]] = d;
  endtask

  function automatic logic [63:0] rd_pte(input logic [PA_W-1:0] pa);
    rd_pte = ptmem[pa[15:0]];
  endfunction

  // ---- 请求任务 -----------------------------------------------------------
  // ITLB：返回本次是否命中 uTLB（0 表示走了 L2/PTW）
  task automatic itlb_get(input logic [VA_W-1:0] va, output bit hit,
                          output logic [PPN_W-1:0] ppn, output logic [1:0] fault,
                          output logic [4:0] cause);
    @(negedge clk);
    itlb_req_valid = 1'b1;
    itlb_req_va    = va;
    #0.2;
    hit = itlb_resp_valid;
    if (!hit) begin
      while (!itlb_resp_valid) @(negedge clk);
    end
    ppn   = itlb_resp_ppn;
    fault = itlb_resp_fault;
    cause = itlb_resp_cause;
    itlb_req_valid = 1'b0;
    @(negedge clk);
  endtask

  task automatic dtlb_get(input int lane, input logic [VA_W-1:0] va,
                          input logic [1:0] acc, output bit hit,
                          output logic [PA_W-1:0] pa, output logic [1:0] fault,
                          output logic [4:0] cause, output logic [VA_W-1:0] tval);
    @(negedge clk);
    dtlb_req_valid[lane] = 1'b1;
    dtlb_req_va[lane]    = va;
    dtlb_req_acc[lane]   = acc;
    #0.2;
    hit = dtlb_resp_valid[lane];
    if (!hit) begin
      while (!dtlb_resp_valid[lane]) @(negedge clk);
    end
    pa    = dtlb_resp_pa[lane];
    fault = dtlb_resp_fault[lane];
    cause = dtlb_resp_cause[lane];
    tval  = dtlb_resp_tval[lane];
    dtlb_req_valid[lane] = 1'b0;
    @(negedge clk);
  endtask

  task automatic do_sfence(input logic [VA_W-1:0] va, input logic [15:0] asid);
    int guard;
    @(negedge clk);
    sfence_valid = 1'b1;
    sfence_va    = va;
    sfence_asid  = asid;
    #0.2;
    while (!sfence_ready) begin
      @(negedge clk);
      #0.2;
    end
    @(negedge clk);
    sfence_valid = 1'b0;
    guard = 0;
    while (!sfence_done) begin
      @(negedge clk);
      guard = guard + 1;
      if (guard > 4000) begin
        $display("FAIL sfence done timeout");
        checks++; errors++;
        break;
      end
    end
    @(negedge clk);
  endtask

  task automatic do_satp_wr(input logic [3:0] mode, input logic [15:0] asid,
                            input logic [MMU_PPN_W-1:0] ppn);
    int guard;
    @(negedge clk);
    satp_mode = mode;
    satp_asid = asid;
    satp_ppn  = ppn;
    satp_wr   = 1'b1;
    @(negedge clk);
    satp_wr   = 1'b0;
    guard = 0;
    while (!sfence_done) begin
      @(negedge clk);
      guard = guard + 1;
      if (guard > 4000) begin
        $display("FAIL satp flush timeout");
        checks++; errors++;
        break;
      end
    end
    @(negedge clk);
  endtask

  // ---- I-330：straddle 命中拍任务（逐拍计数，护栏 C：命中后 ≤4 拍 resp）----
  // 返回：beats=受理到响应的拍数、resps=窗口内响应脉冲数（必须恰 1）。
  task automatic dtlb_get_str(input int lane, input logic [VA_W-1:0] va,
                              input logic [1:0] acc,
                              output int beats, output int resps,
                              output logic [PA_W-1:0] pa,
                              output logic [5:0] attr,
                              output logic [1:0] fault);
    int guard;
    @(negedge clk);
    dtlb_req_valid[lane] = 1'b1;
    dtlb_req_va[lane]    = va;
    dtlb_req_acc[lane]   = acc;
    #0.2;
    // 受理拍采样：straddle 命中在受理沿才置 str_v_q，此刻 ready 仍反映本拍受理。
    beats = dtlb_req_ready[lane] ? 0 : -1;
    resps = 0;
    if (dtlb_resp_valid[lane]) begin
      resps++;
      pa   = dtlb_resp_pa[lane];
      attr = dtlb_resp_attr[lane];
      fault= dtlb_resp_fault[lane];
    end
    guard = 0;
    while (resps == 0 && guard < 64) begin
      @(negedge clk);
      #0.2;
      if (beats >= 0) beats++;
      if (dtlb_resp_valid[lane]) begin
        resps++;
        pa   = dtlb_resp_pa[lane];
        attr = dtlb_resp_attr[lane];
        fault= dtlb_resp_fault[lane];
      end
      guard++;
    end
    dtlb_req_valid[lane] = 1'b0;
    @(negedge clk);
  endtask

  task automatic itlb_get_str(input logic [VA_W-1:0] va,
                              output int beats, output int resps,
                              output logic [PPN_W-1:0] ppn,
                              output logic [5:0] attr,
                              output logic [1:0] fault);
    int guard;
    @(negedge clk);
    itlb_req_valid = 1'b1;
    itlb_req_va    = va;
    #0.2;
    beats = itlb_req_ready ? 0 : -1;
    resps = 0;
    if (itlb_resp_valid) begin
      resps++;
      ppn  = itlb_resp_ppn;
      attr = itlb_resp_attr;
      fault= itlb_resp_fault;
    end
    guard = 0;
    while (resps == 0 && guard < 64) begin
      @(negedge clk);
      #0.2;
      if (beats >= 0) beats++;
      if (itlb_resp_valid) begin
        resps++;
        ppn  = itlb_resp_ppn;
        attr = itlb_resp_attr;
        fault= itlb_resp_fault;
      end
      guard++;
    end
    itlb_req_valid = 1'b0;
    @(negedge clk);
  endtask

  // ---- 页表布局 -----------------------------------------------------------
  localparam logic [MMU_PPN_W-1:0] ROOT  = 'h800;
  localparam logic [MMU_PPN_W-1:0] L1    = 'h801;
  localparam logic [MMU_PPN_W-1:0] L0    = 'h802;
  // 第二套根（B-19 竞争用例用：同 VA 映射到不同物理页，且页号与上面不重叠）
  localparam logic [MMU_PPN_W-1:0] ROOT2 = 'h803;
  localparam logic [MMU_PPN_W-1:0] L1B   = 'h804;
  localparam logic [MMU_PPN_W-1:0] L0B   = 'h805;

  logic [VA_W-1:0] va4k, va4k_b, va2m, va1g, va_fault, va_ad;

  bit           hit;
  logic [PPN_W-1:0] ppn;
  logic [PA_W-1:0]  pa;
  logic [1:0]       fault;
  logic [4:0]       cause;
  logic [VA_W-1:0]  tval;

  initial begin
    // 复位值
    satp_mode = MMU_MODE_SV39;
    satp_asid = 16'h0;
    satp_ppn  = ROOT;
    satp_wr   = 1'b0;
    sysmap_wr = 1'b0;
    priv      = MMU_PRIV_S;
    sum = 1'b0; mxr = 1'b0; mprv = 1'b0; mpp = MMU_PRIV_S;
    adue = 1'b1; pbmte = 1'b0; pmp_perm = 3'b111;
    for (int s = 0; s < 8; s++) begin
      sys_base[s] = '0;
      sys_mask[s] = '1;
      sys_attr[s] = '{c: 1'b1, so: 1'b0, shareable: 1'b1, idempotent: 1'b1,
                      r: 1'b1, w: 1'b1, x: 1'b1, wa: 1'b1, io: 1'b0};
    end
    itlb_req_valid = 1'b0; itlb_req_va = '0;
    dtlb_req_valid = '0; dtlb_req_va = '0; dtlb_req_acc = '0;
    sfence_valid = 1'b0; sfence_va = '0; sfence_asid = '0;
    err_inject = 1'b0;

    for (int i = 0; i < 65536; i++) ptmem[i] = 64'd0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    // L2 TLB 复位后全表清零扫描
    repeat (4) @(posedge clk);
    while (sfence_busy || tlb_busy) @(posedge clk);
    // L2 TLB 复位后全表清零扫描（约 130 拍）
    repeat (200) @(posedge clk);

    va4k    = {27'h0000_0020, 12'h000};
    va4k_b  = {27'h0000_0030, 12'h018};
    va2m    = {27'h0000_0400, 12'h000};
    va1g    = {27'h0010_0000, 12'h000};
    va_fault= {27'h0000_0050, 12'h000};
    va_ad   = {27'h0000_0060, 12'h000};

    // 页表：
    //   ROOT[0] -> L1（非叶子）；L1[0] -> L0（非叶子）
    //   L0[vpn0(0x020)] -> 4K 叶子（RWX，A/D 已置）
    //   L0[vpn0(0x030)] -> 4K 叶子
    //   L0[vpn0(0x050)] -> V=0（走查失败）
    //   L0[vpn0(0x060)] -> 4K 叶子 A=0,D=0（A/D 硬件置位）
    //   L1[vpn1(0x002)] -> 2 MB 叶子；ROOT[vpn2(0x004)] -> 1 GB 叶子
    wr_pte({ROOT, 12'd0}, mk_pte(L1, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h100}, mk_pte(28'h12345, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h180}, mk_pte(28'h23456, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h280}, mk_pte(28'h34567, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b0));
    wr_pte({L0, 12'h300}, mk_pte(28'h45678, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'h010}, mk_pte(28'h50000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    // 1 GB 超级页的 PA 必须 18 位对齐（ppn[17:0]=0）
    wr_pte({ROOT, 12'h020}, mk_pte(28'h80000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));

    // 第二套根：va4k 的同一 VPN 映射到 28'hAAAAA（B-19：换根后必须重新走查）
    wr_pte({ROOT2, 12'd0},   mk_pte(L1B, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1B, 12'd0},     mk_pte(L0B, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0B, 12'h100},   mk_pte(28'hAAAAA, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));

    // ================= Bare（MODE=0）直通 ================================
    satp_mode = MMU_MODE_BARE;
    itlb_get(va4k, hit, ppn, fault, cause);
    chk(fault == 2'd0 && ppn == {1'b0, va4k[VA_W-1:12]}, "Bare ITLB pa=va");
    dtlb_get(0, va4k, MMU_ACC_STORE, hit, pa, fault, cause, tval);
    chk(fault == 2'd0 && pa == {{(PA_W-VA_W){1'b0}}, va4k}, "Bare DTLB pa=va");
    chk(reads == 0, "Bare no PTE read");
    n_bare += 3;
    satp_mode = MMU_MODE_SV39;

    // ================= ITLB 缺失 -> L2 缺失 -> 走查（3 读）================
    begin
      int r0;
      r0 = reads;
      itlb_get(va4k, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, "ITLB miss walk ok");
      chk(ppn == 28'h12345, "ITLB walk ppn");
      chk((reads - r0) == 3, $sformatf("ITLB walk 3 PTE reads (got %0d)", reads - r0));
      n_path += 3;
    end

    // uTLB 命中
    itlb_get(va4k, hit, ppn, fault, cause);
    chk(hit && ppn == 28'h12345, "ITLB second access hits uTLB");
    n_path++;

    // 另一个 uTLB 缺同一 VA -> L2 命中（0 次 PTE 读）
    begin
      int r0;
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd0, "DTLB miss served");
      chk(pa == {28'h12345, 12'h000}, "DTLB L2-hit pa");
      chk((reads - r0) == 0, $sformatf("DTLB L2 hit no PTE read (got %0d)", reads - r0));
      n_path += 3;
    end
    // 再次访问命中 DTLB
    dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(hit && pa == {28'h12345, 12'h000}, "DTLB second access hits uTLB");
    n_path++;

    // ================= DTLB 优先 =========================================
    begin
      int t_itlb, t_dtlb;
      bit h1;
      // 只给一拍请求：两个 uTLB 各自挂起后立即撤销，避免响应后又被当成新请求接收。
      @(negedge clk);
      itlb_req_valid = 1'b1; itlb_req_va = va4k_b;
      dtlb_req_valid[1] = 1'b1; dtlb_req_va[1] = va_fault;
      dtlb_req_acc[1]   = MMU_ACC_LOAD;
      @(negedge clk);
      itlb_req_valid = 1'b0; dtlb_req_valid = '0;
      t_itlb = -1; t_dtlb = -1;
      for (int c = 0; c < 200; c++) begin
        @(negedge clk);
        if (t_dtlb < 0 && dtlb_resp_valid[1]) begin
          t_dtlb = c;
          fault = dtlb_resp_fault[1];
          cause = dtlb_resp_cause[1];
        end
        if (t_itlb < 0 && itlb_resp_valid) t_itlb = c;
        if (t_itlb >= 0 && t_dtlb >= 0) break;
      end
      h1 = (fault == 2'd2);
      chk(t_itlb >= 0 && t_dtlb >= 0, "prio both responses");
      chk(t_dtlb < t_itlb, $sformatf("DTLB served before ITLB (%0d < %0d)", t_dtlb, t_itlb));
      chk(h1 && cause == 5'd13, $sformatf("prio DTLB fault cause 13 (got %0d)", cause));
      n_prio += 3;
      repeat (2) @(negedge clk);
    end

    // ================= A/D 经顶层写回 ====================================
    begin
      int a0, r0;
      logic [63:0] w0;
      a0 = amos;
      r0 = reads;
      dtlb_get(2, va_ad, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd0, $sformatf("A/D store translate ok (fault %0d cause %0d)", fault, cause));
      chk(pa == {28'h45678, 12'h000}, $sformatf("A/D store pa (got %h fault %0d)", pa, fault));
      chk((amos - a0) == 1, $sformatf("A/D one AMO (got %0d)", amos - a0));
      w0 = rd_pte({L0, 12'h300});
      chk(w0[7:6] == 2'b11, "A/D memory word has A|D");
      chk((reads - r0) == 4, $sformatf("A/D walk 3 reads + 1 AMO (got %0d)", reads - r0));
      n_ad += 5;
    end

    // ================= 走查失败定向回送 ==================================
    begin
      int r0;
      r0 = reads;
      dtlb_get(0, va_fault, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd2 && cause == 5'd13, "DTLB walk fault 13");
      chk(tval == va_fault, "DTLB fault tval");
      n_fault += 2;
      itlb_get(va_fault, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd2 && cause == 5'd12, "ITLB walk fault 12");
      n_fault++;
      // ADUE=0 时 A=0 的页也失败（用未缓存的新 VA：TLB 命中不再检查 A/D）
      adue = 1'b0;
      err_inject = 1'b0;
      wr_pte({L0, 12'h380}, mk_pte(28'h56789, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      itlb_get({27'h0000_0070, 12'h000}, hit, ppn, fault, cause);
      chk(fault == 2'd2 && cause == 5'd12,
          $sformatf("ADUE=0 walk fault 12 (got fault %0d cause %0d)", fault, cause));
      n_fault++;
      adue = 1'b1;
      wr_pte({L0, 12'h380}, mk_pte(28'h56789, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    end

    // ================= 超级页 ============================================
    begin
      int r0;
      r0 = reads;
      itlb_get(va2m, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, $sformatf("2M walk ok (fault %0d cause %0d ppn %h)", fault, cause, ppn));
      chk(ppn == 28'h50000, $sformatf("2M base ppn (got %h)", ppn));
      chk((reads - r0) == 2, $sformatf("2M walk 2 reads (got %0d)", reads - r0));
      // 同 2 MB 页内其它 VPN：uTLB 直接命中（size 屏蔽比较）
      itlb_get({27'h0000_0443, 12'h200}, hit, ppn, fault, cause);
      chk(hit, "2M inner VA hits uTLB");
      chk(ppn == 28'h50043, $sformatf("2M inner VA composed ppn (got %h)", ppn));
      r0 = reads;
      itlb_get(va1g, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0 && ppn == 28'h80000,
          $sformatf("1G walk ok (hit %0d fault %0d cause %0d ppn %h)",
                    hit, fault, cause, ppn));
      chk((reads - r0) == 1, $sformatf("1G walk 1 read (got %0d)", reads - r0));
      n_path += 6;
    end

    // ================= sfence(va) 命中超级页（B-18）======================
    // 页内任意 VA 的 sfence 必须清掉整个 2 MB/1 GB 项（uTLB 失效按页大小比较）。
    begin
      int r0;
      itlb_get({27'h0000_0443, 12'h200}, hit, ppn, fault, cause);
      chk(hit, "2M inner cached before sfence");
      do_sfence({27'h0000_0500, 12'h000}, 16'h0);   // 同 2 MB 页内另一个 VA
      r0 = reads;
      itlb_get({27'h0000_0443, 12'h200}, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, "sfence(va) re-walks 2M page");
      chk(ppn == 28'h50043, $sformatf("post-sfence 2M ppn (got %h)", ppn));
      chk((reads - r0) == 2, $sformatf("post-sfence 2M re-walk 2 reads (got %0d)", reads - r0));
      n_flush += 3;
      itlb_get(va1g, hit, ppn, fault, cause);
      chk(hit, "1G cached before sfence");
      do_sfence({27'h0011_0456, 12'h000}, 16'h0);   // 同 1 GB 页内另一个 VA
      r0 = reads;
      itlb_get(va1g, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, "sfence(va) re-walks 1G page");
      chk((reads - r0) == 1, $sformatf("post-sfence 1G re-walk 1 read (got %0d)", reads - r0));
      n_flush += 2;
    end

    // ================= sfence 全表 =======================================
    begin
      int r0;
      bit h1;
      do_sfence('0, 16'h0);
      // 失效后同一 VA 必须重新走查
      r0 = reads;
      itlb_get(va4k, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, "sfence flushed uTLB (re-walk)");
      chk((reads - r0) == 3, "post-sfence re-walk 3 reads");
      n_flush += 2;
      // 失效序列期间请求不被接受
      @(negedge clk);
      sfence_valid = 1'b1; sfence_va = '0; sfence_asid = '0;
      repeat (3) @(negedge clk);
      sfence_valid = 1'b0;
      dtlb_req_valid[0] = 1'b1; dtlb_req_va[0] = va4k_b;
      dtlb_req_acc[0] = MMU_ACC_LOAD;
      #0.2;
      h1 = dtlb_req_ready[0];
      dtlb_req_valid = '0;
      chk(!h1, "requests blocked during flush");
      while (!sfence_done) @(negedge clk);
      repeat (2) @(negedge clk);
      n_flush++;
    end

    // ================= 写 satp -> 全表失效 ===============================
    begin
      int r0;
      do_satp_wr(MMU_MODE_SV39, 16'h5, ROOT);
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd0 && pa == {28'h12345, 12'h000}, "satp wr flushed");
      chk((reads - r0) == 3, "post-satp re-walk 3 reads");
      n_flush += 2;
      // asid 变化后 global=0 项不再命中（重走查）
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(hit, "satp asid=5 entry cached");
      n_flush++;
      do_satp_wr(MMU_MODE_SV39, 16'h5, ROOT);
    end

    // ================= satp 写与 sfence 扫描竞争（B-19）===================
    // 一次只针对其它 VA 的 sfence 正在扫描时写 satp（同 ASID、换页表根）：
    // 该全表失效不能被丢弃，旧根下的翻译必须全部消失并重新走查。
    begin
      int r0;
      bit busy_seen;
      // 换回 ASID=0 / 原根，并让 va4k 在 DTLB 里缓存为旧翻译
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && pa == {28'h12345, 12'h000}, "race: warm-up walk");
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(hit, "race: entry cached before race");

      // 发起只失效 va4k_b 的 sfence，等扫描真正开始后再写 satp
      @(negedge clk);
      sfence_valid = 1'b1;
      sfence_va    = va4k_b;
      sfence_asid  = 16'h0;
      @(negedge clk);
      sfence_valid = 1'b0;
      busy_seen = 1'b0;
      for (int c = 0; c < 20; c++) begin
        @(negedge clk);
        if (sfence_busy) busy_seen = 1'b1;
      end
      chk(busy_seen, "race: flush sequence in flight");
      // 扫描在途时写 satp（同一 ASID，不同页表根）
      satp_mode = MMU_MODE_SV39;
      satp_asid = 16'h0;
      satp_ppn  = ROOT2;
      satp_wr   = 1'b1;
      @(negedge clk);
      satp_wr   = 1'b0;
      // 等两轮序列都排空
      for (int c = 0; c < 4000; c++) begin
        if (!sfence_busy && !tlb_busy) break;
        @(negedge clk);
      end
      chk(!sfence_busy && !tlb_busy, "race: flush quiesced");
      // 旧翻译必须已失效，且走查用的是新根（新 PPN）
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit, $sformatf("satp write during sfence scan flushed uTLB (hit %0d)", hit));
      chk(pa == {28'hAAAAA, 12'h000},
          $sformatf("post-race walk uses new root (pa %h)", pa));
      chk((reads - r0) == 3, $sformatf("post-race re-walk 3 reads (got %0d)", reads - r0));
      n_flush += 3;
      // 回到原根，供后续检查
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
    end

    // ================= satp 全表失效在途时入队 sfence（B-19 反向顺序）=====
    // satp 轮完成时不得弹出队列头（该命令还没执行），队列随后必须照常执行并排空。
    begin
      int r0;
      bit done_seen, push_ok;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(hit, "satp-first: entry cached");
      satp_mode = MMU_MODE_SV39;
      satp_asid = 16'h0;
      satp_ppn  = ROOT;
      satp_wr   = 1'b1;
      @(negedge clk);
      satp_wr   = 1'b0;
      repeat (5) @(negedge clk);
      chk(sfence_busy, "satp-first: satp flush in flight");
      @(negedge clk);
      sfence_valid = 1'b1;
      sfence_va    = va4k_b;
      sfence_asid  = 16'h0;
      #0.2;
      push_ok = sfence_ready;
      @(negedge clk);
      sfence_valid = 1'b0;
      chk(push_ok, "satp-first: sfence accepted during satp flush");
      done_seen = 1'b0;
      for (int c = 0; c < 4000; c++) begin
        if (sfence_done) done_seen = 1'b1;
        if (!sfence_busy && !tlb_busy && done_seen) break;
        @(negedge clk);
      end
      chk(done_seen, "satp-first: done pulse after both rounds");
      chk(!sfence_busy && !tlb_busy, "satp-first: flush quiesced");
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && (reads - r0) == 3,
          $sformatf("satp-first: queue drained, re-walk (hit %0d reads %0d)",
                    hit, reads - r0));
      n_flush += 4;
    end

    // ================= 微刀定向：satp 写→背靠背 sfence→不同 ASID 翻译 ========
    // force_load 微刀的缝：satp 全清命令插队进 skid，同/次拍入队的 sfence 必须
    // 照常排在后面执行（satp 轮不得误弹队列头），随后不同 ASID 的翻译必须在新
    // ASID 下重新走查并缓存（ASID 隔离）。
    begin
      int r0;
      bit done_seen, push_ok;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(hit, "mix: entry cached");
      // satp 写（ASID 7、ROOT2），零空闲拍跟 sfence（同 ASID、另一 VA）
      do_satp_wr(MMU_MODE_SV39, 16'h7, ROOT2);
      push_ok = 1'b0;
      for (int c = 0; c < 100 && !push_ok; c++) begin
        sfence_valid = 1'b1;
        sfence_va    = va4k_b;
        sfence_asid  = 16'h7;
        #0.2;
        push_ok = sfence_ready;
        @(negedge clk);
      end
      sfence_valid = 1'b0;
      chk(push_ok, "mix: sfence accepted after satp write");
      // 两轮（satp 全清 + sfence）都必须排空并各给 done
      done_seen = 1'b0;
      for (int c = 0; c < 4000; c++) begin
        if (sfence_done) done_seen = 1'b1;
        if (!sfence_busy && !tlb_busy && done_seen) break;
        @(negedge clk);
      end
      chk(done_seen, "mix: both rounds done");
      chk(!sfence_busy && !tlb_busy, "mix: quiesced");
      // 不同 ASID（8）的翻译：必须重新走查（无陈旧命中）并按 ROOT2 缓存
      satp_asid = 16'h8;
      @(negedge clk);
      r0 = reads;
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd0,
          $sformatf("mix: asid8 walks fresh (hit %0d fault %0d)", hit, fault));
      chk((reads - r0) == 3,
          $sformatf("mix: asid8 walk 3 reads (got %0d)", reads - r0));
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(hit && pa == {28'hAAAAA, 12'h000},
          $sformatf("mix: asid8 cached (hit %0d pa %h)", hit, pa));
      // ASID 隔离：换回 ASID 7 后不得命中 ASID 8 的项
      satp_asid = 16'h7;
      @(negedge clk);
      dtlb_get(0, va4k, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit, "mix: asid7 misses asid8 entry");
      n_flush += 5;
      // 回原根，供后续检查
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
    end


    // ================= I-330 跨段超级页（attr 进项 + 3 拍 straddle 流水）====
    // sysmap：段0 = [0x8000_0000,0x800F_FFFF] cacheable(MEM)；段1 = [0x8010_0000,
    // 0x801F_FFFF] NC。2 MB 叶覆盖 0x8000_0000–0x801F_FFFF ⇒ 跨段（fill 判出
    // straddle=1），命中拍走 3 拍慢路径，逐 PA 给出所在段属性；4 KB 对照项零拍。
    begin
      localparam logic [MMU_PPN_W-1:0] SP2M = 28'h80000; // PA 0x8000_0000（2MB 对齐）
      logic [VA_W-1:0] vaA, vaB, vaHi, va4kc;
      logic [5:0] attrA6, attrB6, attrNew;
      logic [5:0] attrA, attrB;
      logic [PA_W-1:0] paA;
      logic [1:0] faultA;
      int bA, rA, bB, rB, bC, rC;
      logic [PPN_W-1:0] ppnI;
      logic [5:0] attrI;
      logic [1:0] faultI;
      // 段属性（pma_attr_t）与对应 attr6（{c,~c,io,idem,share,wa}）
      pma_attr_t mem_a, nc_a;
      mem_a = '{c:1'b1, so:1'b0, shareable:1'b1, idempotent:1'b1,
                r:1'b1, w:1'b1, x:1'b1, wa:1'b1, io:1'b0};
      nc_a  = '{c:1'b0, so:1'b0, shareable:1'b0, idempotent:1'b1,
                r:1'b1, w:1'b0, x:1'b1, wa:1'b0, io:1'b0};
      attrA6 = mmu_attr_out(mem_a, MMU_PBMT_PMA);
      attrB6 = mmu_attr_out(nc_a,  MMU_PBMT_PMA);
      // sysmap：seg0 = 0x80000 & ~8'hFF；seg1 = 0x80100 & ~8'hFF（1 MB 每段）
      sys_base[0] = (PA_W-13)'(28'h80000);
      sys_mask[0] = (PA_W-13)'(28'h000FF);
      sys_attr[0] = mem_a;
      sys_base[1] = (PA_W-13)'(28'h80100);
      sys_mask[1] = (PA_W-13)'(28'h000FF);
      sys_attr[1] = nc_a;
      // 2 MB 叶：ROOT[vpn2=8] -> L1S（非叶）；L1S[vpn1=0] -> PA 0x8000_0000
      // （覆盖 0x8000_0000–0x801F_FFFF ⇒ 跨段0/段1）
      wr_pte({ROOT, 12'h040}, mk_pte(28'h807, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      wr_pte({28'h807, 12'h000}, mk_pte(SP2M, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      // 4 KB 对照：vpn1=3 -> 新表 L0C=0x806，L0C[vpn0=5] -> PA 0x8000_5000（段0）
      wr_pte({L1, 12'h018},   mk_pte(28'h806, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      wr_pte({28'h806, 12'h028}, mk_pte(28'h80005, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      vaA  = (VA_W'(8) << 30) | VA_W'(28'h0000_1000);   // PA 0x8000_1000（段0）
      vaB  = (VA_W'(8) << 30) | VA_W'(28'h001A_0000);   // PA 0x801A_0000（段1）
      vaHi = (VA_W'(8) << 30) | VA_W'(28'h001F_F000);   // PA 0x801F_F000（段1 页末）
      va4kc= {27'h0000_605, 12'h000};                   // vpn={0,3,5}（新 L0 表）
      // 先全表失效，保证全新走查
      do_sfence('0, 16'h0);

      // ---- ① 首击（走查填充 straddle 项，resp 走慢路径）-------------------
      dtlb_get_str(0, vaA, MMU_ACC_LOAD, bA, rA, paA, attrA, faultA);
      chk(rA == 1 && faultA == 2'd0, $sformatf("str: first resp once (r=%0d fault=%0d)", rA, faultA));
      chk(paA == 40'h8000_1000, $sformatf("str: first pa (got %h)", paA));
      chk(attrA == attrA6, $sformatf("str: seg0 attr (got %02h exp %02h)", attrA, attrA6));
      chk(bA >= 0, "str: first accepted");
      n_str += 3;

      // ---- ② 同项换 VA 命中：基址段属性直出、零拍（A-230 关键断言）--------
      dtlb_get_str(0, vaB, MMU_ACC_LOAD, bB, rB, paA, attrB, faultA);
      chk(rB == 1 && faultA == 2'd0, "str: second resp once");
      chk(paA == 40'h801A_0000, $sformatf("str: second pa (got %h)", paA));
      chk(attrB == attrA6,
          $sformatf("str: hi-VA takes BASE-seg attr (got %02h exp %02h)", attrB, attrA6));
      chk(bB == 0, $sformatf("str: cached cross-seg hit zero-beat (got %0d)", bB));
      n_str += 3;

      // ---- ③ 二连击：同一 VA 背靠背两次命中，确认 str_v_q 释放 -------------
      dtlb_get_str(1, vaHi, MMU_ACC_LOAD, bC, rC, paA, attrB, faultA);
      chk(rC == 1 && paA == 40'h801F_F000 && attrB == attrA6,
          $sformatf("str: page-end va (pa %h attr %02h)", paA, attrB));
      chk(bC == 0, $sformatf("str: page-end zero-beat (got %0d)", bC));
      // 背靠背：lane0 立刻再打 vaA，req_ready 必须重新置起（str_v 已释放）
      dtlb_get_str(0, vaA, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
      chk(rC == 1 && bC == 0 && attrA == attrA6 && paA == 40'h8000_1000,
          $sformatf("str: back-to-back re-hit (beats %0d attr %02h)", bC, attrA));
      n_str += 2;

      // ---- ④ 4 KB 对照项：缓存命中零拍（straddle 恒 0）--------------------
      dtlb_get_str(2, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
      chk(rC == 1 && faultA == 2'd0 && paA == 40'h8000_5000,
          $sformatf("4k ctrl: walk+fill resp (pa %h)", paA));
      chk(attrA == attrA6, $sformatf("4k ctrl: cached attr (got %02h)", attrA));
      dtlb_get_str(2, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
      chk(rC == 1 && bC == 0 && attrA == attrA6 && paA == 40'h8000_5000,
          $sformatf("4k ctrl: zero-beat hit (beats %0d attr %02h)", bC, attrA));
      n_str += 2;

      // ---- ⑤ ITLB 侧跨段页：基址段属性、零拍命中（A-230）------------------
      itlb_get_str(vaB, bB, rB, ppnI, attrI, faultI);   // 走查+填充拍响应
      chk(rB == 1 && faultI == 2'd0 && attrI == attrA6,
          $sformatf("str: itlb base attr (got %02h fault %0d)", attrI, faultI));
      chk(ppnI == 28'h801A0, $sformatf("str: itlb ppn (got %h)", ppnI));
      itlb_get_str(vaA, bB, rB, ppnI, attrI, faultI);   // 走查+填充拍响应
      chk(rB == 1 && attrI == attrA6 && ppnI == 28'h80001,
          $sformatf("str: itlb lo-VA base attr (got %02h ppn %h)", attrI, ppnI));
      itlb_get_str(vaB, bB, rB, ppnI, attrI, faultI);   // uTLB 命中：零拍
      chk(rB == 1 && attrI == attrA6 && bB == 0,
          $sformatf("str: itlb hit zero-beat (attr %02h beats %0d)", attrI, bB));
      n_str += 3;

      // ---- ⑦ sysmap 重写 → 1 拍 uTLB 清除 → attr 跟随新表（护栏 1）--------
      begin
        pma_attr_t io_a;
        io_a = '{c:1'b0, so:1'b1, shareable:1'b0, idempotent:1'b0,
                 r:1'b1, w:1'b1, x:1'b0, wa:1'b0, io:1'b1};
        attrNew = mmu_attr_out(io_a, MMU_PBMT_PMA);
        dtlb_get_str(0, vaA, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        chk(attrA == attrA6 && bC == 0, "str-flush: cached attr before rewrite");
        sys_attr[0] = io_a;
        @(negedge clk);
        sysmap_wr = 1'b1;
        @(negedge clk);
        sysmap_wr = 1'b0;
        dtlb_get_str(0, vaA, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        chk(rC == 1 && attrA == attrNew,
            $sformatf("str-flush: attr follows new sysmap (got %02h exp %02h)", attrA, attrNew));
        dtlb_get_str(2, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        chk(rC == 1 && attrA == attrNew && paA == 40'h8000_5000,
            $sformatf("str-flush: 4k attr follows (got %02h)", attrA));
        n_str += 3;
        sys_attr[0] = mem_a;
        sys_base[0] = '0; sys_mask[0] = '1;
        sys_base[1] = '0; sys_mask[1] = '1;
        sys_attr[1] = mem_a;
        do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
      end

      // ---- ⑧ L2 命中回填的属性持久性（Main 复盘指令 #1 的行为证据）--------
      begin
        logic [VA_W-1:0] va4kd;
        va4kd = {27'h0000_605, 12'h600};                // vpn={0,3,6} → PA 0x8000_6000
        wr_pte({28'h806, 12'h030}, mk_pte(28'h80006, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
        dtlb_get_str(0, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        chk(attrA == attrA6 && paA == 40'h8000_5000,
            $sformatf("l2fill: walk fill attr (got %02h)", attrA));
        dtlb_get_str(0, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        chk(rC == 1 && bC == 0 && attrA == attrA6, "l2fill: cached hit attr ok");
        for (int k = 0; k < 48; k++) begin
          dtlb_get_str(1, va4kd, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
        end
        begin
          int r0;
          r0 = reads;
          dtlb_get_str(0, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
          chk((reads - r0) == 0, $sformatf("l2fill: served from L2 (reads %0d)", reads - r0));
          chk(attrA == attrA6 && paA == 40'h8000_5000,
              $sformatf("l2fill: L2-fill beat attr (got %02h pa %h)", attrA, paA));
          dtlb_get_str(0, va4kc, MMU_ACC_LOAD, bC, rC, paA, attrA, faultA);
          chk(rC == 1 && bC == 0 && attrA == attrA6,
              $sformatf("l2fill: post-transient hit attr (got %02h beats %0d)", attrA, bC));
        end
        n_str += 3;
      end

      // ---- ⑨ A-230 隔离验证：跨段两个 VA 都取基址段（段0）属性 ------------
      begin
        logic [5:0] attrX;
        attrX = attrA6;
        sys_base[0] = (PA_W-13)'(28'h80000);
        sys_mask[0] = (PA_W-13)'(28'h000FF);
        sys_attr[0] = mem_a;
        sys_base[1] = (PA_W-13)'(28'h80100);
        sys_mask[1] = (PA_W-13)'(28'h000FF);
        sys_attr[1] = nc_a;
        do_sfence('0, 16'h0);
        dtlb_get_str(0, vaB, MMU_ACC_LOAD, bC, rC, paA, attrX, faultA);
        chk(rC == 1 && faultA == 2'd0 && paA == 40'h801A_0000,
            $sformatf("A-230: hi-VA pa (got %h)", paA));
        chk(attrX == attrA6,
            $sformatf("A-230: hi-VA takes BASE-seg attr (got %02h exp %02h)", attrX, attrA6));
        dtlb_get_str(0, vaB, MMU_ACC_LOAD, bC, rC, paA, attrX, faultA);
        chk(rC == 1 && bC == 0 && attrX == attrA6,
            $sformatf("A-230: cached hit base attr (got %02h beats %0d)", attrX, bC));
        n_str += 2;
        sys_base[0] = '0; sys_mask[0] = '1;
        sys_base[1] = '0; sys_mask[1] = '1;
        sys_attr[1] = mem_a;
        do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
      end
    end

    chk(!parity_err, "no parity error");
    chk(!err_inject, "adue path no bus error");

    $display("CASE path_fills=%0d", n_path);
    $display("CASE dtlb_priority=%0d", n_prio);
    $display("CASE ad_update=%0d", n_ad);
    $display("CASE fault_forward=%0d", n_fault);
    $display("CASE flush_seq=%0d", n_flush);
    $display("CASE bare=%0d", n_bare);
    $display("CASE straddle=%0d", n_str);
    $display("CASE pte_reads=%0d", reads);
    $display("CASE pte_amos=%0d", amos);
    $display("TB mmu_top: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #600000;
    $display("TB mmu_top: TIMEOUT");
    $display("TB mmu_top: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
