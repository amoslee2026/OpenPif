// tb_mmu_sv39.sv — Sv39 端到端定向 TB（页表在内存里，经顶层走查/权限/A/D/失效）
//
// 覆盖（`sv39.json` 的证据来源）
//   - 4 KB / 2 MB / 1 GB 页的端到端翻译（PTE 读次数 3/2/1、PA 合成、同页内其它 VA
//     命中 uTLB）；
//   - 权限矩阵（全在顶层端到端跑）：U 页 + SUM、U 态访问 S 页、MXR、M 态忽略 PTE、
//     `R=0&W=1` 保留编码、V=0、非叶子走到 L0、2 MB/1 GB 超级页未对齐；cause
//     12/13/15 + tval；
//   - MPRV（MPP=U 时数据侧按 U 检查，取指侧不受影响）；
//   - A/D 硬件置位：PTE 内存字可观测（A 单独置位 / A|D 同时置位）；
//   - `sfence.vma` 四种变体：global 项、其它 ASID 项的保留行为；
//   - 写 `satp`（换根）后同 VA 重新走查得到新 PA；`satp.MODE=0` 直通。
//
// 判据：打印 "PASS n, FAIL m" 与 CASE 计数（run.sh 汇总到 logs/mmu/latest/sv39.json）。
`timescale 1ns/1ps
module tb_mmu_sv39;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int c_4k = 0, c_2m = 0, c_1g = 0, c_ad = 0, c_perm = 0, c_sfence = 0, c_satp = 0;
  int c_isa = 0;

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
  logic                  sysmap_wr;   // I-330：未用，置 0

  logic [3:0]            satp_mode;
  logic [15:0]           satp_asid;
  logic [MMU_PPN_W-1:0]  satp_ppn;
  logic                  satp_wr;
  logic [1:0]            priv, mpp;
  logic                  sum, mxr, mprv;
  logic                  adue, pbmte;
  logic [2:0]            pmp_perm;
  logic [7:0][PA_W-13:0] sys_base, sys_mask;
  pma_attr_t [7:0]       sys_attr;

  logic             itlb_req_valid;
  logic [VA_W-1:0]  itlb_req_va;
  logic             itlb_req_ready;
  logic             itlb_resp_valid;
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

  // ---- PTE 内存模型 -------------------------------------------------------
  logic [63:0] ptmem [0:65535];
  logic        pend_q, amo_q;
  logic [PA_W-1:0] pa_q;
  logic [63:0] mask_q;
  logic [1:0]  cnt_q;
  logic [63:0] rsp_data_q;
  logic        rsp_valid_q;
  int          reads, amos;

  assign ptw_req_ready = !pend_q && !ptw_rsp_valid;

  // 注意：本块用 always 而非 always_ff——ptmem 还要被 initial 预置和 wr_pte 任务
  // 写入（always_ff 的变量不允许被其它进程写，VCS 报 Error-[ICPD]）。语义不变。
  always @(posedge clk) begin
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
  assign ptw_rsp_err   = 1'b0;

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

  // ---- 请求 ---------------------------------------------------------------
  task automatic itlb_get(input logic [VA_W-1:0] va, output bit hit,
                          output logic [PPN_W-1:0] ppn, output logic [1:0] fault,
                          output logic [4:0] cause);
    @(negedge clk);
    itlb_req_valid = 1'b1;
    itlb_req_va    = va;
    #0.2;
    hit = itlb_resp_valid;
    if (!hit) while (!itlb_resp_valid) @(negedge clk);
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
    if (!hit) while (!dtlb_resp_valid[lane]) @(negedge clk);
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
      if (guard > 6000) begin
        $display("FAIL sfence timeout");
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
      if (guard > 6000) begin
        $display("FAIL satp timeout");
        checks++; errors++;
        break;
      end
    end
    @(negedge clk);
  endtask

  // ---- 页表布局 -----------------------------------------------------------
  localparam logic [MMU_PPN_W-1:0] ROOT  = 'h800;
  localparam logic [MMU_PPN_W-1:0] L1    = 'h801;
  localparam logic [MMU_PPN_W-1:0] L0    = 'h802;
  // 第二套页表放在 PA 0x014000/0x015000/0x016000（ptmem 按 pa[15:0] 索引，
  // 不能与第一套的 0x000000/0x001000/0x002000 重叠）。
  localparam logic [MMU_PPN_W-1:0] ROOT2 = 'h014;
  localparam logic [MMU_PPN_W-1:0] L1_2  = 'h015;
  localparam logic [MMU_PPN_W-1:0] L0_2  = 'h016;
  // 第三套（非叶 A/D、PTE.N、保留位语义）只借用一张一级表。
  localparam logic [MMU_PPN_W-1:0] L1_3  = 'h017;

  logic [VA_W-1:0] va_s, va_u, va_ro, va_xo, va_bad, va_v0, va_nonleaf, va_ad;
  logic [VA_W-1:0] va_xo_u, va_napot_ok, va_napot_bad, va_rsv55, va_rsw;
  logic [VA_W-1:0] va_svade, va_ppn_of, va_nleaf_d, va_nleaf_a, va_nleaf_d1;
  logic [VA_W-1:0] va_2m, va_2m_bad, va_1g, va_1g_bad, va_glob;

  bit              hit;
  logic [PPN_W-1:0] ppn;
  logic [PA_W-1:0] pa;
  logic [1:0]      fault;
  logic [4:0]      cause;
  logic [VA_W-1:0] tval;

  initial begin
    satp_mode = MMU_MODE_SV39;
    satp_asid = 16'h0;
    satp_ppn  = ROOT;
    satp_wr   = 1'b0;
    priv = MMU_PRIV_S;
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
    for (int i = 0; i < 65536; i++) ptmem[i] = 64'd0;

    // VA：vpn0 = 0x10..、vpn1 = 2/3、vpn2 = 5/6
    va_s      = {27'h0000_0010, 12'h010};   // S 页 RWX
    va_u      = {27'h0000_0011, 12'h020};   // U 页 RWX
    va_ro     = {27'h0000_0012, 12'h030};   // 只读
    va_xo     = {27'h0000_0013, 12'h040};   // 只执行
    va_bad    = {27'h0000_0014, 12'h050};   // R=0&W=1
    va_v0     = {27'h0000_0015, 12'h060};   // V=0
    va_nonleaf= {27'h0000_0016, 12'h070};   // 非叶子
    va_ad     = {27'h0000_0017, 12'h080};   // A/D=0
    va_glob   = {27'h0000_0018, 12'h090};   // G=1
    va_2m     = {27'h0000_0400, 12'h000};
    va_2m_bad = {27'h0000_0600, 12'h000};
    va_1g     = {27'h0014_0000, 12'h000};   // vpn2 = 5
    va_1g_bad = {27'h0018_0000, 12'h000};   // vpn2 = 6
    // PTE 语义组（见下方「PTE 语义」段）：vpn0 = 0x1E..0x24，非叶组 vpn2 = 0x10/0x11
    va_xo_u      = {27'h0000_001E, 12'h020};  // U + X-only 叶
    va_napot_ok  = {27'h0000_001F, 12'h008};  // PTE.N=1 且 ppn[3:0]=1000（64 KiB 合法编码）
    va_napot_bad = {27'h0000_0020, 12'h000};  // PTE.N=1 非标准编码
    va_rsv55     = {27'h0000_0021, 12'h000};  // PTE[55] 保留位置 1
    va_rsw       = {27'h0000_0022, 12'h000};  // RSW=11（软件保留，硬件忽略）
    va_svade     = {27'h0000_0023, 12'h000};  // A=0,D=0 叶（ADUE=0 ⇒ Svade）
    va_ppn_of    = {27'h0000_0024, 12'h000};  // PPN 超出 PA 宽度
    va_nleaf_d   = {27'h0040_0000, 12'h000};  // 根项非叶 + D（vpn2 = 0x10）
    va_nleaf_a   = {27'h0044_0000, 12'h000};  // 根项非叶 + A（vpn2 = 0x11）
    va_nleaf_d1  = {27'h0044_0200, 12'h000};  // level-1 非叶 + D（vpn1 = 1）

    // 页表 1
    wr_pte({ROOT, 12'd0}, mk_pte(L1, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h080}, mk_pte(28'h11111, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h088}, mk_pte(28'h22222, 1, 1, 1, 1, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h090}, mk_pte(28'h33333, 1, 0, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h098}, mk_pte(28'h44444, 0, 0, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h0A0}, mk_pte(28'h55555, 0, 1, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h0A8}, mk_pte(28'h66666, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b0));
    wr_pte({L0, 12'h0B0}, mk_pte(L1,      0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h0B8}, mk_pte(28'h77777, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h0C0}, mk_pte(28'h88888, 1, 1, 1, 0, 1, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'h010}, mk_pte(28'h90000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'h018}, mk_pte(28'h90000 | 28'h008, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({ROOT, 12'h028}, mk_pte(28'hC0000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({ROOT, 12'h030}, mk_pte(28'hC0000 | 28'h20000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));

    // 页表 2（换根用）：同 VA -> 不同 PA
    wr_pte({ROOT2, 12'd0}, mk_pte(L1_2, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1_2, 12'd0}, mk_pte(L0_2, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0_2, 12'h080}, mk_pte(28'hAAAAA, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));

    // 页表 1 追加：PTE 语义组（vpn0 = 0x1E..0x24；L0 的 0x0F0..0x120 未被占用）
    wr_pte({L0, 12'h0F0}, mk_pte(28'hDD000, 0, 0, 1, 1, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h0F8}, mk_pte(28'hDE008, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b1, 1'b1));
    wr_pte({L0, 12'h100}, mk_pte(28'hDE001, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b1, 1'b1));
    wr_pte({L0, 12'h108}, mk_pte(28'hDF000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1)
                          | (64'h1 << 55));
    wr_pte({L0, 12'h110}, mk_pte(28'hE0000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1)
                          | (64'h3 << 8));
    wr_pte({L0, 12'h118}, mk_pte(28'hE1000, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h120}, mk_pte(28'h0, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1)
                          | (64'h1 << (10 + MMU_PPN_W)));
    wr_pte({L0, 12'h000}, mk_pte(28'hEE100, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    // 非叶 A/D 组（第三套一级表）
    wr_pte({ROOT, 12'h080}, mk_pte(L1_3, 0, 0, 0, 0, 0, 0, 1, 2'd0, 1'b0, 1'b1)); // vpn2=0x10 非叶 + D
    wr_pte({ROOT, 12'h088}, mk_pte(L1_3, 0, 0, 0, 0, 0, 1, 0, 2'd0, 1'b0, 1'b1)); // vpn2=0x11 非叶 + A
    wr_pte({L1_3, 12'h000}, mk_pte(28'hEE000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L1_3, 12'h008}, mk_pte(L0, 0, 0, 0, 0, 0, 0, 1, 2'd0, 1'b0, 1'b1));    // level-1 非叶 + D

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);
    // L2 TLB 复位后全表清零扫描
    repeat (220) @(posedge clk);

    // ================= 4 KB：基础翻译 ==================================
    begin
      int r0;
      r0 = reads;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, $sformatf("4K fetch ok (fault %0d)", fault));
      chk(ppn == 28'h11111, $sformatf("4K fetch ppn (got %h)", ppn));
      chk((reads - r0) == 3, "4K walk 3 reads");
      c_4k += 3;
      dtlb_get(0, va_s, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(!hit && fault == 2'd0 && pa == {28'h11111, 12'h010}, "4K load pa");
      c_4k += 2;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit, "4K refetch hits uTLB");
      c_4k++;
    end

    // ================= 权限矩阵 ========================================
    // U 页 + SUM
    priv = MMU_PRIV_S; sum = 1'b0;
    dtlb_get(0, va_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13, $sformatf("S load U page SUM=0 -> 13 (%0d)", cause));
    chk(tval == va_u, "S load U page tval");
    c_perm += 2;
    sum = 1'b1;
    dtlb_get(0, va_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd0 && pa == {28'h22222, 12'h020}, "S load U page SUM=1 ok");
    c_perm++;
    sum = 1'b0;
    priv = MMU_PRIV_U;
    dtlb_get(0, va_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd0, "U load U page ok");
    // U 态访问 S 页
    dtlb_get(0, va_s, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13, "U load S page -> 13");
    c_perm += 2;
    // U 页取指：S 态 -> 12；U 态 -> 0
    priv = MMU_PRIV_S;
    itlb_get(va_u, hit, ppn, fault, cause);
    chk(fault == 2'd2 && cause == 5'd12, "S fetch U page -> 12");
    priv = MMU_PRIV_U;
    itlb_get(va_u, hit, ppn, fault, cause);
    chk(fault == 2'd0, "U fetch U page ok");
    c_perm += 2;
    // 只读页 store -> 15，load ok
    priv = MMU_PRIV_S;
    dtlb_get(0, va_ro, MMU_ACC_STORE, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd15, "RO page store -> 15");
    dtlb_get(0, va_ro, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd0, "RO page load ok");
    // uTLB 命中路径的 store 权限判定：项已在表内（上一拍 load 填过）仍需报 15
    dtlb_get(0, va_ro, MMU_ACC_STORE, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd15 && tval == va_ro,
        $sformatf("RO page store hit -> 15 tval=VA (%0d %h)", cause, tval));
    c_perm += 2;
    // 只执行页 load：MXR=0 -> 13，MXR=1 -> ok
    dtlb_get(0, va_xo, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13, "XO page load MXR=0 -> 13");
    mxr = 1'b1;
    dtlb_get(0, va_xo, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd0, "XO page load MXR=1 ok");
    mxr = 1'b0;
    c_perm += 2;
    // M 态忽略 PTE 权限
    priv = MMU_PRIV_M;
    dtlb_get(0, va_ro, MMU_ACC_STORE, hit, pa, fault, cause, tval);
    chk(fault == 2'd0, "M store RO page ok");
    c_perm++;
    // R=0&W=1 保留编码
    priv = MMU_PRIV_S;
    dtlb_get(0, va_bad, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13, "R=0&W=1 load -> 13");
    c_perm++;
    // V=0 / 非叶子
    dtlb_get(0, va_v0, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13 && tval == va_v0, "V=0 load -> 13");
    itlb_get(va_v0, hit, ppn, fault, cause);
    chk(fault == 2'd2 && cause == 5'd12, "V=0 fetch -> 12");
    dtlb_get(0, va_nonleaf, MMU_ACC_STORE, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd15, "non-leaf at L0 -> 15");
    c_perm += 3;

    // ================= MPRV ============================================
    mprv = 1'b1; mpp = MMU_PRIV_U; priv = MMU_PRIV_S; sum = 1'b0;
    dtlb_get(0, va_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd0, "MPRV MPP=U load U page ok");
    dtlb_get(0, va_s, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2 && cause == 5'd13, "MPRV MPP=U load S page -> 13");
    // 取指侧不受 MPRV 影响：S 页取指正常
    dtlb_get(1, va_s, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
    chk(fault == 2'd2, "MPRV lane1 also U (data side)");
    c_perm += 3;
    mprv = 1'b0; mpp = MMU_PRIV_S; priv = MMU_PRIV_S;
    itlb_get(va_s, hit, ppn, fault, cause);
    chk(fault == 2'd0, "MPRV off fetch S page ok");
    c_perm++;

    // ================= A/D =============================================
    begin
      int a0;
      logic [63:0] w0;
      a0 = amos;
      dtlb_get(0, va_ad, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {28'h77777, 12'h080}, "A/D store pa");
      chk((amos - a0) == 1, "A/D one AMO");
      w0 = rd_pte({L0, 12'h0B8});
      chk(w0[7:6] == 2'b11, "A/D memory A|D");
      chk((w0 & ~64'hC0) == (mk_pte(28'h77777, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1) & ~64'hC0),
          "A/D other bits preserved");
      c_ad += 4;
      // 已访问页再次访问：不再发 AMO
      a0 = amos;
      dtlb_get(1, va_ad, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd0, "A/D second access ok");
      chk((amos - a0) == 0, "A/D second access no AMO");
      c_ad += 2;
      // A=0,D=1 的 load 只置 A（新 VA：vpn0 0x19）
      wr_pte({L0, 12'h0C8}, mk_pte(28'hBBBBB, 1, 1, 1, 0, 0, 0, 1, 2'd0, 1'b0, 1'b1));
      dtlb_get(2, {27'h0000_0019, 12'h000}, MMU_ACC_LOAD,
               hit, pa, fault, cause, tval);
      chk(fault == 2'd0, "A-only load ok");
      chk(rd_pte({L0, 12'h0C8})[7:6] == 2'b11, "A-only load sets A keeps D");
      c_ad += 2;
    end

    // ================= 超级页 ==========================================
    begin
      int r0;
      r0 = reads;
      itlb_get(va_2m, hit, ppn, fault, cause);
      chk(fault == 2'd0 && ppn == 28'h90000, $sformatf("2M ok (fault %0d ppn %h)", fault, ppn));
      chk((reads - r0) == 2, "2M 2 reads");
      itlb_get({27'h0000_0455, 12'h100}, hit, ppn, fault, cause);
      chk(hit && ppn == 28'h90055, "2M inner VA hit + ppn compose");
      c_2m += 3;
      itlb_get(va_2m_bad, hit, ppn, fault, cause);
      chk(fault == 2'd2 && cause == 5'd12, "2M misaligned -> 12");
      c_2m++;
      r0 = reads;
      itlb_get(va_1g, hit, ppn, fault, cause);
      chk(fault == 2'd0 && ppn == 28'hC0000, $sformatf("1G ok (fault %0d ppn %h)", fault, ppn));
      chk((reads - r0) == 1, "1G 1 read");
      itlb_get({27'h0014_0123, 12'h000}, hit, ppn, fault, cause);
      chk(hit && ppn == 28'hC0123, "1G inner VA hit + ppn compose");
      c_1g += 4;
      dtlb_get(0, va_1g_bad, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd15, "1G misaligned store -> 15");
      c_1g++;
    end

    // ================= sfence 变体 ======================================
    // 语义：rs1=x0 -> 全 VA；rs2=x0 -> 全 ASID（含 global）。只有「VA+ASID 精确」
    // 才按项清；uTLB 侧四种变体都精确（L2 侧的精度退化见 openpif_l2tlb I-5）。
    begin
      // asid=0 下填充 va_s（非 global）与 va_glob（G=1）
      satp_asid = 16'h0;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit && fault == 2'd0 && ppn == 28'h11111,
          $sformatf("sfence prep va_s (hit %0d ppn %h)", hit, ppn));
      itlb_get(va_glob, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0 && ppn == 28'h88888, "sfence prep global");
      c_sfence += 2;

      // (a) sfence ASID=1：asid=0 项与 global 项都保留
      do_sfence('0, 16'h1);
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit, "sfence asid=1 keeps asid=0");
      itlb_get(va_glob, hit, ppn, fault, cause);
      chk(hit, "sfence asid=1 keeps global");
      c_sfence += 2;

      // (b) 切到 asid=2 -> va_s 不命中（ASID 不匹配），走查后填入 asid=2 项
      satp_asid = 16'h2;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit && ppn == 28'h11111, "asid switch -> miss + walk");
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit, "asid=2 entry cached");
      c_sfence += 2;

      // sfence ASID=2：清 asid=2 项，asid=0 项保留
      do_sfence('0, 16'h2);
      satp_asid = 16'h2;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit, "sfence asid=2 flushes asid=2");
      satp_asid = 16'h0;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit, "sfence asid=2 keeps asid=0");
      c_sfence += 2;

      // (c) 仅 VA=va_s（rs2=x0，全 ASID）：清 va_s 所有项，其它 VA 保留
      do_sfence(va_s, 16'h0);
      satp_asid = 16'h0;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit && fault == 2'd0, "sfence va flushes va_s");
      itlb_get(va_glob, hit, ppn, fault, cause);
      chk(hit, "sfence va keeps other va (global)");
      c_sfence += 2;

      // (d) VA+ASID 精确（asid=2 的项）
      satp_asid = 16'h2;
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit && ppn == 28'h11111, "asid=2 refill for exact flush");
      do_sfence(va_s, 16'h2);
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit, "sfence va+asid flushes exact");
      c_sfence += 2;

      // (e) 全表：global 也清
      itlb_get(va_glob, hit, ppn, fault, cause);
      chk(hit, "global still cached before full flush");
      do_sfence('0, 16'h0);
      itlb_get(va_glob, hit, ppn, fault, cause);
      chk(!hit, "sfence all flushes global");
      c_sfence += 2;
      satp_asid = 16'h0;
    end

    // ================= satp 换根 / MODE=0 ===============================
    begin
      // 当前根下 va_s -> 0x11111；换根后 -> 0xAAAAA
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT2);
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(!hit && ppn == 28'hAAAAA, $sformatf("satp switch re-walk ppn (got %h)", ppn));
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(hit && ppn == 28'hAAAAA, "satp switch entry cached");
      c_satp += 2;
      // MODE=0：直通
      do_satp_wr(MMU_MODE_BARE, 16'h0, ROOT2);
      itlb_get(va_s, hit, ppn, fault, cause);
      chk(fault == 2'd0 && ppn == {1'b0, va_s[VA_W-1:12]}, "MODE=0 ITLB pa=va");
      dtlb_get(0, va_s, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {{(PA_W-VA_W){1'b0}}, va_s}, "MODE=0 DTLB pa=va");
      c_satp += 2;
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
    end

    // ================= 官方 MMU 用例（ct_mmu_basic.s）复盘 =================
    // 依据 vendor_tb/tests/cases/MMU/ct_mmu_basic.s：
    //   satp = {MODE=Sv39, ASID=1, PPN=0x40}；`MMU_PTW_1G 0x0,0x0,0xef,0x0` 只往
    //   根表写 **VPN2=0** 的 1G 叶（PA 0x4_0000，PTE=0xEF =
    //   V|R|W|X|G|A|D，**U=0**），随后 `mret` 到 S 态 0x8000_0772（TEST1），
    //   再对 0x3_0000 做 sd/ld。
    // 本 TB 用 PPN=0x04A 代表同一份根表（ptmem 按 pa[15:0] 索引，0x4A000 与既有
    // 页表索引不重叠），PTE 内容/特权与用例逐位一致。判据：
    //   ① 根项缺 VPN2=2（用例的 VA 0x8000_0772 落在第二个 1G 区）→ 取指 12；
    //   ② 补上 VPN2=2 的同款 1G 叶（0xEF）→ 取指命中，PA=VA（1G 恒等）；
    //   ③ 对照：同页写成 U=1（0xDF）时 S 态取指 12（规范口径，厂商用例不是这样）；
    //   ④ 用例的数据访问 0x3_0000 命中 VPN2=0 的 0xEF 叶 → S 态 store 正常。
    begin
      localparam logic [MMU_PPN_W-1:0] ROOT_O = 28'h04A;
      localparam logic [VA_W-1:0]      VA_O   = 39'h0000_0000_8000_0772;
      localparam logic [VA_W-1:0]      VA_D   = 39'h0000_0000_0003_0000;
      logic [MMU_PPN_W-1:0] root_o_pa;
      root_o_pa = ROOT_O;

      priv = MMU_PRIV_S; sum = 1'b0; mxr = 1'b0; mprv = 1'b0; mpp = MMU_PRIV_S;
      do_satp_wr(MMU_MODE_SV39, 16'h1, ROOT_O);
      // 用例自己写的那一项：VPN2=0 的 1G 恒等叶，0xEF（U=0）
      wr_pte({root_o_pa, 12'd0}, mk_pte(28'h0, 1, 1, 1, 0, 1, 1, 1, 2'd0, 1'b0, 1'b1));
      chk(rd_pte({root_o_pa, 12'd0}) == 64'hEF, "official MMU: root[0] == 0xEF (U=0)");

      // ① VPN2=2 未写 ⇒ S 态取指 0x8000_0772 页错误
      itlb_get(VA_O, hit, ppn, fault, cause);
      chk(fault == 2'd2 && cause == 5'd12,
          $sformatf("official MMU: unmapped VPN2=2 fetch -> 12 (fault %0d cause %0d)", fault, cause));
      c_perm += 2;

      // ② 补 VPN2=2 的同款 1G 叶（0xEF）⇒ 取指命中
      wr_pte({root_o_pa, 12'd16}, mk_pte(28'h80000, 1, 1, 1, 0, 1, 1, 1, 2'd0, 1'b0, 1'b1));
      do_sfence('0, 16'h0);
      itlb_get(VA_O, hit, ppn, fault, cause);
      chk(fault == 2'd0 && ppn == 28'h80000,
          $sformatf("official MMU: 0xEF leaf S fetch ok (fault %0d ppn %h)", fault, ppn));
      c_perm++;

      // ③ 对照：同页写成 U=1（0xDF）⇒ S 态取指 12（SUM 不放开取指）
      wr_pte({root_o_pa, 12'd16}, mk_pte(28'h80000, 1, 1, 1, 1, 1, 1, 1, 2'd0, 1'b0, 1'b1));
      do_sfence('0, 16'h0);
      itlb_get(VA_O, hit, ppn, fault, cause);
      chk(fault == 2'd2 && cause == 5'd12, "official MMU: U=1 leaf S fetch -> 12 (对照)");
      c_perm++;
      // 恢复 0xEF
      wr_pte({root_o_pa, 12'd16}, mk_pte(28'h80000, 1, 1, 1, 0, 1, 1, 1, 2'd0, 1'b0, 1'b1));
      do_sfence('0, 16'h0);

      // ④ 数据侧：0x3_0000 命中 0xEF 的 VPN2=0 恒等叶
      dtlb_get(0, VA_D, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {{(PA_W-VA_W){1'b0}}, VA_D},
          $sformatf("official MMU: data 0x3_0000 store ok (fault %0d pa %h)", fault, pa));
      c_perm++;

      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
    end

    // ================= PTE 语义（I-208 定向）=============================
    // 每类语义一条定向用例：MXR（U 态）、SUM（S 态 store/取指）、非叶 A/D、
    // Svade（ADUE=0 时 A/D 缺失必须报 page fault 且不改内存）、PTE 保留位/
    // RSW/PPN 超宽、PTE.N（Svnapot 由 MMU_SVNAPOT 门控）。
    begin
      // ---- MXR：U 态 X-only 叶（ACT `cp_xpage_mxr{set,unset}_read_u` 的形状）--
      priv = MMU_PRIV_U; sum = 1'b0; mxr = 1'b0; mprv = 1'b0;
      dtlb_get(0, va_xo_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd13, "U XO page load MXR=0 -> 13");
      dtlb_get(0, va_xo_u, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd15, "U XO page store MXR=0 -> 15");
      itlb_get(va_xo_u, hit, ppn, fault, cause);
      chk(fault == 2'd0, "U XO page fetch ok");
      mxr = 1'b1;
      dtlb_get(0, va_xo_u, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {28'hDD000, 12'h020}, "U XO page load MXR=1 ok");
      dtlb_get(1, va_xo_u, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd15, "U XO page store MXR=1 still 15");
      c_isa += 5;

      // ---- SUM：S 态访问 U 页（store 放行，取指一律不许）------------------
      priv = MMU_PRIV_S; mxr = 1'b0; sum = 1'b0;
      dtlb_get(0, va_u, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd15 && tval == va_u,
          $sformatf("S store U page SUM=0 -> 15 tval=VA (%0d %h)", cause, tval));
      sum = 1'b1;
      dtlb_get(0, va_u, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {28'h22222, 12'h020}, "S store U page SUM=1 ok");
      itlb_get(va_u, hit, ppn, fault, cause);
      chk(fault == 2'd2 && cause == 5'd12, "S fetch U page SUM=1 still 12");
      sum = 1'b0;
      c_isa += 2;

      // ---- 非叶 PTE 的 A/D（M-M-16；ACT nleaf_pte_DAU 与本仓 M-M-16 冲突）--
      dtlb_get(0, va_nleaf_d, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(MMU_NONLEAF_AD_FAULT ? (fault == 2'd2 && cause == 5'd13)
                               : (fault == 2'd0 && pa == {28'hEE000, 12'h000}),
          $sformatf("nonleaf(root) D: M-M-16=%0b fault=%0d", MMU_NONLEAF_AD_FAULT, fault));
      dtlb_get(0, va_nleaf_a, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(MMU_NONLEAF_AD_FAULT ? (fault == 2'd2 && cause == 5'd13)
                               : (fault == 2'd0 && pa == {28'hEE000, 12'h000}),
          $sformatf("nonleaf(root) A: M-M-16=%0b fault=%0d", MMU_NONLEAF_AD_FAULT, fault));
      dtlb_get(0, va_nleaf_d1, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(MMU_NONLEAF_AD_FAULT ? (fault == 2'd2 && cause == 5'd15)
                               : (fault == 2'd0 && pa == {28'hEE100, 12'h000}),
          $sformatf("nonleaf(lvl1) D: M-M-16=%0b fault=%0d", MMU_NONLEAF_AD_FAULT, fault));
      c_isa += 3;

      // ---- Svade：ADUE=0 时叶 PTE 的 A/D 缺失必须 page fault 且不动内存 -----
      adue = 1'b0;
      dtlb_get(0, va_svade, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd13, "ADUE=0 A=0 load -> 13");
      chk(rd_pte({L0, 12'h118})[7:6] == 2'b00, "ADUE=0 leaves A/D untouched");
      dtlb_get(0, va_svade, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd15, "ADUE=0 A=0 store -> 15");
      adue = 1'b1;
      dtlb_get(0, va_svade, MMU_ACC_STORE, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {28'hE1000, 12'h000}, "ADUE=1 A=0 store ok");
      chk(rd_pte({L0, 12'h118})[7:6] == 2'b11, "ADUE=1 sets A|D");
      c_isa += 5;

      // ---- 保留位 / RSW / PPN 超 PA 宽度 ---------------------------------
      dtlb_get(0, va_rsv55, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd13, "PTE[55] reserved -> 13");
      dtlb_get(0, va_rsw, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd0 && pa == {28'hE0000, 12'h000}, "RSW bits ignored");
      dtlb_get(0, va_ppn_of, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd13, "PPN beyond PA width -> 13");
      c_isa += 3;

      // ---- PTE.N=1 64K（Svnapot）：PA = {ppn[27:4], vpn[3:0], va[11:0]} ------
      // 注意 `va[15:12] == vpn[3:0]`（VA[38:12]=vpn），所以区内偏移就是 VA[15:0]：
      // 本条 VA vpn=0x1F → 偏移 0xF → PA = {0xDE00, 0xF, 0x008} = 0xDE00F008。
      // （旧期望 0xDE001008 是「区内第 2 页」的值，与本条 VA 不符，2026-11-30 更正。）
      dtlb_get(0, va_napot_ok, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(MMU_SVNAPOT ? (fault == 2'd0 && pa == {28'hDE00F, 12'h008})
                      : (fault == 2'd2 && cause == 5'd13),
          $sformatf("PTE.N=1 64K encoding: SVNAPOT=%0b fault=%0d pa=%010h (期望 %010h)",
                    MMU_SVNAPOT, fault, pa, {28'hDE00F, 12'h008}));
      c_isa++;
      if (MMU_SVNAPOT) begin
        logic [PA_W-1:0] p0, p1, p2;
        logic [1:0] f0, f1, f2;
        logic itlb_f, itlb_f2;
        logic [PPN_W-1:0] itlb_ppn;
        logic [4:0] uc;
        // 16 个 4 KiB 页共享一个物理 64 KiB：Svnapot 要求 16 个表项复制同一 PTE。
        // 取 vpn 0x50..0x5F（PA 0xDE000000 起，与上面单页用例同一物理区）。
        for (int i = 0; i < 16; i++) begin
          logic [11:0] off;                    // 必须显式截到 12 bit：int 参与拼接会把高位带进 PA
          off = 12'((12'h50 + i) * 8);
          wr_pte({L0, off}, mk_pte(28'hDE008, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b1, 1'b1));
        end
        do_sfence('0, 16'h0);
        dtlb_get(0, 39'h0000_0005_0008, MMU_ACC_LOAD, hit, p0, f0, uc, tval);   // vpn 0x50, off 0
        // 清 uTLB 后再取块中：uTLB 未命中 ⇒ 走 L2 命中（阵列行带 napot 位、比较掩 vpn[3:0]）
        do_sfence('0, 16'h0);
        dtlb_get(0, 39'h0000_0005_5008, MMU_ACC_LOAD, hit, p1, f1, uc, tval);   // vpn 0x55, off 5
        dtlb_get(0, 39'h0000_0005_F008, MMU_ACC_LOAD, hit, p2, f2, uc, tval);   // vpn 0x5F, off F
        chk(f0 == 2'd0 && p0 == {28'hDE000, 12'h008},
            $sformatf("64K NAPOT 块首 PA (f=%0d pa=%010h cause=%0d)", f0, p0, uc));
        chk(f1 == 2'd0 && p1 == {28'hDE005, 12'h008},
            $sformatf("64K NAPOT 块中 PA (f=%0d pa=%010h cause=%0d)", f1, p1, uc));
        chk(f2 == 2'd0 && p2 == {28'hDE00F, 12'h008},
            $sformatf("64K NAPOT 块尾 PA (f=%0d pa=%010h cause=%0d)", f2, p2, uc));
        // 权限共享：区内另一端（不同 4 KiB 页）也按同一 PTE 的 perm 判（W=0 ⇒ store 15）
        for (int i = 0; i < 16; i++) begin
          logic [11:0] off;
          off = 12'((12'h60 + i) * 8);
          wr_pte({L0, off}, mk_pte(28'hDE408, 1, 0, 1, 0, 0, 1, 1, 2'd0, 1'b1, 1'b1));
        end
        do_sfence('0, 16'h0);
        dtlb_get(0, 39'h0000_0006_0008, MMU_ACC_STORE, hit, p0, f0, uc, tval);
        dtlb_get(0, 39'h0000_0006_F008, MMU_ACC_STORE, hit, p1, f1, uc, tval);
        chk(f0 == 2'd2 && uc == 5'd15, "64K NAPOT W=0 store（块首）-> 15");
        chk(f1 == 2'd2 && uc == 5'd15, "64K NAPOT W=0 store（块尾）-> 15");
        itlb_get(39'h0000_0006_0008, hit, itlb_ppn, itlb_f, uc);
        chk(itlb_f == 2'd0 && itlb_ppn == 28'hDE400,
            "64K NAPOT 取指：PPN = {ppn[27:4], vpn[3:0]}（X=1 放行）");
        // A/D 目标是**被访问那一页**的 PTE（不是区内首页）：A=D=0，adue=1
        for (int i = 0; i < 16; i++) begin
          logic [11:0] off;
          off = 12'((12'h70 + i) * 8);
          wr_pte({L0, off}, mk_pte(28'hDE808, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b1, 1'b1));
        end
        do_sfence('0, 16'h0);
        adue = 1'b1;
        dtlb_get(0, 39'h0000_0007_5008, MMU_ACC_LOAD, hit, p0, f0, uc, tval);   // vpn 0x75
        chk(f0 == 2'd0, $sformatf("64K NAPOT A=0 load（ADUE=1）翻译成功 (f=%0d cause=%0d)", f0, uc));
        chk(rd_pte({L0, 12'h3A8})[6] == 1'b1, "NAPOT A/D 落在被访问页的 PTE（0x75）");
        chk(rd_pte({L0, 12'h380})[6] == 1'b0, "NAPOT A/D 不碰区内首页 PTE（0x70）");
        chk(rd_pte({L0, 12'h3A8})[7] == 1'b0, "NAPOT load 只置 A，不动 D");
        // 交付态（Svade）：ADUE=0 时 NAPOT 叶的 A/D 缺失与 4 KiB 同口径 —— 报 13/15，
        // 且**不写** PTE（NAPOT 不能成为绕过 A/D 判定的后门）。
        for (int i = 0; i < 16; i++) begin
          logic [11:0] off;
          off = 12'((12'h70 + i) * 8);
          wr_pte({L0, off}, mk_pte(28'hDE808, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b1, 1'b1));
        end
        do_sfence('0, 16'h0);
        adue = 1'b0;
        dtlb_get(0, 39'h0000_0007_5008, MMU_ACC_LOAD, hit, p0, f0, uc, tval);
        chk(f0 == 2'd2 && uc == 5'd13, $sformatf("NAPOT A=0 load + ADUE=0 -> 13 (f=%0d c=%0d)", f0, uc));
        chk(rd_pte({L0, 12'h3A8})[7:6] == 2'b00, "NAPOT ADUE=0 不改 PTE 的 A/D");
        dtlb_get(0, 39'h0000_0007_5008, MMU_ACC_STORE, hit, p0, f0, uc, tval);
        chk(f0 == 2'd2 && uc == 5'd15, $sformatf("NAPOT A=0 store + ADUE=0 -> 15 (f=%0d c=%0d)", f0, uc));
        adue = 1'b1;
        c_isa += 13;
      end
      dtlb_get(0, va_napot_bad, MMU_ACC_LOAD, hit, pa, fault, cause, tval);
      chk(fault == 2'd2 && cause == 5'd13, "PTE.N=1 non-64K encoding -> 13");
      c_isa += 2;

      priv = MMU_PRIV_S; sum = 1'b0; mxr = 1'b0; adue = 1'b1; mprv = 1'b0;
    end

    chk(!parity_err, "no parity error");

    $display("CASE pages_4k=%0d", c_4k);
    $display("CASE pages_2m=%0d", c_2m);
    $display("CASE pages_1g=%0d", c_1g);
    $display("CASE ad_update=%0d", c_ad);
    $display("CASE permission_faults=%0d", c_perm);
    $display("CASE sfence_asid=%0d", c_sfence);
    $display("CASE satp_switch=%0d", c_satp);
    $display("CASE pte_semantics=%0d", c_isa);
    $display("CASE pte_reads=%0d", reads);
    $display("CASE pte_amos=%0d", amos);
    $display("TB mmu_sv39: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #900000;
    $display("TB mmu_sv39: TIMEOUT");
    $display("TB mmu_sv39: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

  initial begin
    sysmap_wr = 1'b0;   // I-330：单元 TB 不测 sysmap 重写 flush
  end

endmodule
