// tb_dtlb_lsu.sv — LSU ↔ DTLB 接线（I-104）的端口级定向 TB
//
// 目标：证明数据访存真的走「VA → 页表 → PA」翻译，而不是 PA=VA 直通。
// DUT = `openpif_mmu_top`（ITLB/DTLB/L2 TLB/PTW 全在）+ `openpif_lsu_dtlb_ports`
// （LSU 侧那一段端口映射/握手，和 `temp/dtlb/lsu_dtlb.patch` 里实例化的是同一个）。
//
// 覆盖
//   T1 两级页表走查（root→L1→L0）后 **store** 的 PA ≠ VA，且等于 PTE 指向的 PA；
//   T2 命中同拍：同一 VA 再访问，第一个周期 `xlate_ok_o` 即为 1（不添拍）；
//   T3 两个 load 同拍并行（端口 0/1），两个 PA 各自正确、互不串扰；
//   T4 翻译后 PA 落在无 sysmap 段的 Device 区 ⇒ attr → nc=1/mmio=1（PMA 生效）；
//   T5 只读页上的 store ⇒ fault=MMU_PAGE、cause=15（store page fault）；
//   T6 同拍两条 store：DTLB 只有 1 个 store 端口 ⇒ `store_port_busy_o=1`、
//      lane1 的 `xlate_ok_o=0`（被压后），下一拍 lane1 才拿到 PA（串行化证据）；
//   T7 AMO（端口 2）与 load（端口 1）同拍并行；
//   T8 Bare 模式（satp.MODE=0）：PA = 零扩展 VA 且**零等待**（同拍可用）；
//   T9 本地故障（lane_need=0）不发 DTLB 请求、`xlate_ok_o` 立即为 1。
//
// 判据：打印 "PASS n, FAIL m"（run.sh 汇总）。证据行 "VA2PA ..." 给出逐条映射。
`timescale 1ns/1ps
module tb_dtlb_lsu;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int c_xlate = 0, c_attr = 0, c_perm = 0, c_par = 0, c_bare = 0;
  int c_str = 0;   // I-330 跨段超级页定向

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

  // ---- MMU 侧 CSR / sysmap ------------------------------------------------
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

  openpif_mmu_top dut_mmu (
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

  // ---- LSU 侧端口前端（与 lsu_dtlb.patch 中实例化的是同一个模块）---------
  logic [1:0]            lane_v, lane_store, lane_need;
  logic [1:0][VA_W-1:0]  lane_va;
  logic [1:0][1:0]       lane_acc;
  logic [1:0]            xok;
  logic [1:0][PA_W-1:0]  xpa;
  logic [1:0][1:0]       xfault;
  logic [1:0][4:0]       xcause;
  logic [1:0][VA_W-1:0]  xtval;
  logic [1:0][5:0]       xattr;
  logic                  store_busy;

  openpif_lsu_dtlb_ports u_ports (
      .clk_i             (clk),
      .rst_n_i           (rst_n),
      .lane_v_i          (lane_v),
      .lane_va_i         (lane_va),
      .lane_store_i      (lane_store),
      .lane_need_i       (lane_need),
      .lane_acc_i        (lane_acc),
      .dtlb_req_valid_o  (dtlb_req_valid),
      .dtlb_req_ready_i  (dtlb_req_ready),
      .dtlb_req_va_o     (dtlb_req_va),
      .dtlb_req_acc_o    (dtlb_req_acc),
      .dtlb_resp_valid_i (dtlb_resp_valid),
      .dtlb_resp_pa_i    (dtlb_resp_pa),
      .dtlb_resp_fault_i (dtlb_resp_fault),
      .dtlb_resp_cause_i (dtlb_resp_cause),
      .dtlb_resp_tval_i  (dtlb_resp_tval),
      .dtlb_resp_attr_i  (dtlb_resp_attr),
      .xlate_ok_o        (xok),
      .xlate_pa_o        (xpa),
      .xlate_fault_o     (xfault),
      .xlate_cause_o     (xcause),
      .xlate_tval_o      (xtval),
      .xlate_attr_o      (xattr),
      .store_port_busy_o (store_busy),
      // RVV S3：向量翻译口本 TB 不驱动（占用端口 2 的优先级由 tb_lsu_vec 覆盖）
      .vec_v_i           (1'b0),
      .vec_va_i          ('0),
      .vec_acc_i         (2'd0),
      .vec_ok_o          (),
      .vec_pa_o          (),
      .vec_fault_o       (),
      .vec_cause_o       (),
      .vec_tval_o        (),
      .vec_attr_o        ()
  );

  // ---- PTE 内存模型（PTW 只读 probe 的对端）-------------------------------
  logic [63:0] ptmem [0:65535];
  logic        pend_q, amo_q;
  logic [PA_W-1:0] pa_q;
  logic [63:0] mask_q;
  logic [1:0]  cnt_q;
  logic [63:0] rsp_data_q;
  logic        rsp_valid_q;
  int          reads, amos;

  assign ptw_req_ready = !pend_q && !ptw_rsp_valid;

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
                                         input logic [1:0] pbmt);
    logic [63:0] p;
    p = 64'd0;
    p[0] = 1'b1; p[1] = r; p[2] = w; p[3] = x; p[4] = u; p[5] = g;
    p[6] = a; p[7] = d;
    p[53:10] = {{(44-MMU_PPN_W){1'b0}}, ppn};
    p[62:61] = pbmt;
    return p;
  endfunction

  task automatic wr_pte(input logic [PA_W-1:0] pa, input logic [63:0] d);
    ptmem[pa[15:0]] = d;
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
  // 两级页表：root → L1 → L0（Sv39 三级走查的 L2/L1/L0），叶子 4 KB。
  // ptmem 按 pa[15:0] 索引：0x300000/0x301000/0x302000 → 0x0000/0x1000/0x2000。
  localparam logic [MMU_PPN_W-1:0] ROOT = 'h300;
  localparam logic [MMU_PPN_W-1:0] L1   = 'h301;
  localparam logic [MMU_PPN_W-1:0] L0   = 'h302;

  // VA：vpn2 = 1，vpn1 = 0，vpn0 = 1..4
  logic [VA_W-1:0] va_a, va_b, va_dev, va_ro;
  logic [PA_W-1:0] pa_a, pa_b, pa_dev, pa_ro;
  logic [VA_W-1:0] va_bare;

  bit               ok, ok_imm;
  logic [PA_W-1:0]  rpa;
  logic [1:0]       rfault;
  logic [4:0]       rcause;
  logic [VA_W-1:0]  rtval;
  logic [5:0]       rattr;

  // ---- 一条 lane 的翻译请求（模拟 LSU I1：ok 同拍可用才算受理）------------
  task automatic xlate_one(input int lane, input logic [VA_W-1:0] va,
                           input bit store, input logic [1:0] acc,
                           input bit need,
                           output bit ok_imm, output bit ok_done,
                           output logic [PA_W-1:0] pa,
                           output logic [1:0] fault, output logic [4:0] cause,
                           output logic [VA_W-1:0] tval,
                           output logic [5:0] attr);
    @(negedge clk);
    lane_v[lane]     = need;
    lane_need[lane]  = need;
    lane_va[lane]    = va;
    lane_store[lane] = store;
    lane_acc[lane]   = acc;
    #0.2;
    ok_imm = xok[lane];                       // 命中同拍？
    while (!xok[lane]) @(negedge clk);
    ok_done = 1'b1;
    pa    = xpa[lane];
    fault = xfault[lane];
    cause = xcause[lane];
    tval  = xtval[lane];
    attr  = xattr[lane];
    @(negedge clk);                           // 受理：本拍取用后撤请求
    lane_v[lane]    = 1'b0;
    lane_need[lane] = 1'b0;
  endtask

  initial begin
    satp_mode = MMU_MODE_SV39;
    satp_asid = 16'h0;
    satp_ppn  = ROOT;
    satp_wr   = 1'b0;
    priv = MMU_PRIV_S;
    sum = 1'b0; mxr = 1'b0; mprv = 1'b0; mpp = MMU_PRIV_S;
    adue = 1'b0; pbmte = 1'b0; pmp_perm = 3'b111;
    // sysmap：段 0 = DRAM 8 MB（MEM，可缓存）；其余段不匹配（base 取不可能值、
    //   mask=0）⇒ 落在段外的 PA（如 UART 窗口）走 PMA 默认 Device（so=1,io=1）。
    for (int s = 0; s < 8; s++) begin
      sys_base[s] = 28'hFFFFFF;
      sys_mask[s] = '0;
      sys_attr[s] = '{c: 1'b1, so: 1'b0, shareable: 1'b1, idempotent: 1'b1,
                      r: 1'b1, w: 1'b1, x: 1'b1, wa: 1'b1, io: 1'b0};
    end
    sys_base[0] = 28'h80000;              // PA 0x8000_0000 起 1 MB（I-330 跨段用例）
    sys_mask[0] = 28'h0FF;                // 2^8 × 4 KB = 1 MB
    sys_attr[0] = '{c: 1'b1, so: 1'b0, shareable: 1'b1, idempotent: 1'b1,
                    r: 1'b1, w: 1'b1, x: 1'b1, wa: 1'b1, io: 1'b0};   // MEM
    // seg1 = 0x8010_0000 起 1 MB Device（与 seg0 属性不同 ⇒ 2 MB 页跨段）
    sys_base[1] = 28'h80100;
    sys_mask[1] = 28'h0FF;
    sys_attr[1] = '{c: 1'b0, so: 1'b1, shareable: 1'b0, idempotent: 1'b0,
                    r: 1'b1, w: 1'b1, x: 1'b0, wa: 1'b0, io: 1'b1};   // Device
    // seg2 = 0x300_000 起 1 MB MEM：本 TB 的**页表本体**（ROOT/L1/L0 = PPN 0x300/301/302）
    //   落在这里。PTW 现在按手册 M-M-12 判「PTE 访存必须落在内存段」，段外的假 PA
    //   会被判 access fault ⇒ 必须把页表所在区显式声明为 MEM，否则全表走查失败。
    //   数据目标的假 PA（0x10/0x20）与 Device 目标 0x1000_0000 仍留在段外，语义不变。
    sys_base[2] = 28'h300;
    sys_mask[2] = 28'h0FF;
    sys_attr[2] = '{c: 1'b1, so: 1'b0, shareable: 1'b1, idempotent: 1'b1,
                    r: 1'b1, w: 1'b1, x: 1'b1, wa: 1'b1, io: 1'b0};   // MEM

    itlb_req_valid = 1'b0; itlb_req_va = '0;
    lane_v = '0; lane_need = '0; lane_va = '0; lane_store = '0; lane_acc = '0;
    sfence_valid = 1'b0; sfence_va = '0; sfence_asid = '0;
    for (int i = 0; i < 65536; i++) ptmem[i] = 64'd0;

    va_a   = 39'h0000_0000_4000_1010;     // vpn0=1
    va_b   = 39'h0000_0000_4000_2020;     // vpn0=2
    va_dev = 39'h0000_0000_4000_3000;     // vpn0=3 → UART（Device）
    va_ro  = 39'h0000_0000_4000_4008;     // vpn0=4 → 只读页
    va_bare= 39'h0000_0000_8000_1010;     // Bare 模式落在 DRAM 段内
    pa_a   = 40'h00_8000_1010;
    pa_b   = 40'h00_8000_2020;
    pa_dev = 40'h00_1000_0000;            // UART 窗口（sysmap 段外 ⇒ 默认 Device）
    pa_ro  = 40'h00_8000_3008;

    // root[vpn2=1] → L1；L1[vpn1=0] → L0
    wr_pte({ROOT, 12'd8},  mk_pte(L1, 0, 0, 0, 0, 0, 0, 0, 2'd0));
    wr_pte({L1,   12'd0},  mk_pte(L0, 0, 0, 0, 0, 0, 0, 0, 2'd0));
    // L0 叶子：A/B/DEV 全权限；RO 只读（R=1,W=0）；A/D 预置（ADUE=0）
    wr_pte({L0, 12'h008},  mk_pte(28'h80001, 1, 1, 1, 0, 0, 1, 1, 2'd0));
    wr_pte({L0, 12'h010},  mk_pte(28'h80002, 1, 1, 1, 0, 0, 1, 1, 2'd0));
    wr_pte({L0, 12'h018},  mk_pte(28'h10000, 1, 1, 1, 0, 0, 1, 1, 2'd0));
    wr_pte({L0, 12'h020},  mk_pte(28'h80003, 1, 0, 0, 0, 0, 1, 1, 2'd0));

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);
    repeat (220) @(posedge clk);          // L2 TLB 复位扫描

    // ================= T1：走查 + store 的 PA≠VA ========================
    begin
      int r0;
      r0 = reads;
      xlate_one(0, va_a, 1'b1, MMU_ACC_STORE, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(!ok_imm, "T1 store 首次访问是未命中（需要走查）");
      chk((reads - r0) == 3, $sformatf("T1 走查 3 次 PTE 读（got %0d）", reads - r0));
      chk(rfault == MMU_OK, $sformatf("T1 store 无故障（got %0d）", rfault));
      chk(rpa == pa_a, $sformatf("T1 store PA = PTE 指向的 PA（got %h）", rpa));
      chk(rpa != {{(PA_W-VA_W){1'b0}}, va_a}, "T1 store PA ≠ VA（真翻译，非直通）");
      chk(rattr[5] == 1'b1, "T1 DRAM 页 attr.cacheable = 1");
      chk(!(xattr[0][3] | (xattr[0][4] & ~xattr[0][2])), "T1 DRAM 页 mmio = 0");
      c_xlate++;
    end

    // ================= T2：命中同拍（不添拍）============================
    begin
      int t0;
      t0 = $time;
      xlate_one(0, va_a, 1'b0, MMU_ACC_LOAD, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(ok_imm, "T2 已填充 VA 的 load 在请求第一拍就 xlate_ok（同拍命中）");
      chk(rpa == pa_a, $sformatf("T2 命中 PA（got %h）", rpa));
      chk(($time - t0) <= 4, "T2 命中路径零等待（≤2 拍握手机器开销）");
      c_xlate++;
    end

    // ================= T3：两个 load 同拍并行（端口 0/1）================
    begin
      bit imm0, imm1;
      // 预热 VA_B
      xlate_one(1, va_b, 1'b0, MMU_ACC_LOAD, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(rpa == pa_b, "T3 预热 VA_B 的 PA");
      @(negedge clk);
      lane_v = 2'b11; lane_need = 2'b11;
      lane_va = {va_b, va_a};
      lane_store = 2'b00;
      lane_acc = {MMU_ACC_LOAD, MMU_ACC_LOAD};
      #0.2;
      imm0 = xok[0]; imm1 = xok[1];
      chk(imm0 && imm1, "T3 两条 load 同拍都拿到翻译（端口 0/1 并行）");
      chk(xpa[0] == pa_a && xpa[1] == pa_b, "T3 两个 lane 的 PA 互不串扰");
      chk(xpa[0] != xpa[1], "T3 两个不同 VA 得到两个不同 PA");
      $display("VA2PA T3 par  va0=%h->%h va1=%h->%h", va_a, xpa[0], va_b, xpa[1]);
      @(negedge clk);
      lane_v = '0; lane_need = '0;
      c_par++;
    end

    // ================= T4：翻译后 PA 的 Device 属性 =====================
    begin
      xlate_one(1, va_dev, 1'b0, MMU_ACC_LOAD, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(rfault == MMU_OK, $sformatf("T4 Device 读无故障（got %0d）", rfault));
      chk(rpa == pa_dev, $sformatf("T4 PA = 0x1000_0000（got %h）", rpa));
      chk(rattr[5] == 1'b0, "T4 Device 页 attr.cacheable = 0 ⇒ nc");
      chk(rattr[3] == 1'b1, "T4 Device 页 attr.io = 1 ⇒ mmio");
      chk((rattr[4] & ~rattr[2]) == 1'b1, "T4 Device 页「非可缓存且非幂等」⇒ mmio");
      $display("VA2PA T4 device va=%h -> pa=%h attr=%b", va_dev, rpa, rattr);
      c_attr++;
    end

    // ================= T5：只读页 store ⇒ cause 15 ======================
    begin
      xlate_one(0, va_ro, 1'b1, MMU_ACC_STORE, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(rfault == MMU_PAGE, $sformatf("T5 只读页 store → MMU_PAGE（got %0d）", rfault));
      chk(rcause == 5'd15, $sformatf("T5 cause = store page fault(15)（got %0d）", rcause));
      chk(rtval == va_ro, "T5 tval = 故障 VA");
      $display("VA2PA T5 fault va=%h cause=%0d tval=%h", va_ro, rcause, rtval);
      c_perm++;
    end

    // ================= T6：同拍两条 store → 单 store 端口串行化 =========
    begin
      bit imm0, imm1;
      logic [PA_W-1:0] pa_l0;
      @(negedge clk);
      lane_v = 2'b11; lane_need = 2'b11;
      lane_va = {va_b, va_a};
      lane_store = 2'b11;
      lane_acc = {MMU_ACC_STORE, MMU_ACC_STORE};
      #0.2;
      imm0 = xok[0]; imm1 = xok[1];
      pa_l0 = xpa[0];
      chk(store_busy, "T6 同拍两条 store 时端口 2 归 lane0（store_port_busy=1）");
      chk(imm0, "T6 lane0 的 store 本拍拿到翻译");
      chk(!imm1, "T6 lane1 的 store 本拍被压后（唯一 store 端口被占）");
      chk(dtlb_req_valid[2] && dtlb_req_va[2] == va_a,
          "T6 端口 2 的请求是 lane0 的 VA");
      chk(pa_l0 == pa_a, $sformatf("T6 lane0 store PA（got %h）", pa_l0));
      @(negedge clk);              // 放掉 lane0，lane1 下一拍再拿端口
      lane_v[0] = 1'b0; lane_need[0] = 1'b0;
      #0.2;
      chk(!store_busy, "T6 lane0 走后 store_port_busy 撤销");
      chk(xok[1], "T6 lane1 的 store 下一拍拿到翻译（串行化完成）");
      chk(xpa[1] == pa_b, $sformatf("T6 lane1 store PA（got %h）", xpa[1]));
      $display("VA2PA T6 2store va0=%h->%h va1=%h->%h", va_a, pa_l0, va_b, xpa[1]);
      @(negedge clk);
      lane_v = '0; lane_need = '0; lane_store = '0;
      c_par++;
    end

    // ================= T7：AMO（端口 2）与 load（端口 1）同拍 ===========
    begin
      @(negedge clk);
      lane_v = 2'b11; lane_need = 2'b11;
      lane_va = {va_dev, va_a};
      lane_store = 2'b01;                  // lane0 是 AMO（store 类）
      lane_acc = {MMU_ACC_LOAD, MMU_ACC_AMO};
      #0.2;
      chk(xok[0] && xok[1], "T7 AMO（端口 2）与 load（端口 1）同拍并行");
      chk(xpa[0] == pa_a, $sformatf("T7 AMO 的 PA（got %h）", xpa[0]));
      chk(xpa[1] == pa_dev, $sformatf("T7 并行 load 的 PA（got %h）", xpa[1]));
      chk(dtlb_req_acc[2] == MMU_ACC_AMO, "T7 端口 2 的 ACC = AMO");
      $display("VA2PA T7 amo/load va=%h->%h va=%h->%h", va_a, xpa[0], va_dev, xpa[1]);
      @(negedge clk);
      lane_v = '0; lane_need = '0; lane_store = '0;
      c_par++;
    end

    // ================= T8：Bare 模式 = 零等待直通 =======================
    begin
      do_satp_wr(MMU_MODE_BARE, 16'h0, ROOT);
      xlate_one(0, va_bare, 1'b0, MMU_ACC_LOAD, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(ok_imm, "T8 Bare 模式第一拍即 xlate_ok（零等待）");
      chk(rpa == {{(PA_W-VA_W){1'b0}}, va_bare}, "T8 Bare 模式 PA = 零扩展 VA");
      chk(rfault == MMU_OK, "T8 Bare 模式无故障");
      chk(rattr[5] == 1'b1, "T8 Bare 模式 PA 落在 DRAM 段 ⇒ cacheable（attr 生效）");
      $display("VA2PA T8 bare va=%h -> pa=%h attr=%b", va_bare, rpa, rattr);
      do_satp_wr(MMU_MODE_SV39, 16'h0, ROOT);
      c_bare++;
    end

    // ================= T9：本地故障的 op 不查 TLB =======================
    begin
      @(negedge clk);
      lane_v[0] = 1'b1; lane_need[0] = 1'b0;      // 本地故障（misalign 等）
      lane_va[0] = 39'h0000_0000_4000_1FFF;
      lane_store[0] = 1'b1; lane_acc[0] = MMU_ACC_STORE;
      #0.2;
      chk(xok[0], "T9 lane_need=0 时 xlate_ok 立即为 1（不阻塞发射）");
      chk(dtlb_req_valid[2] == 1'b0, "T9 本地故障不发 DTLB 请求");
      @(negedge clk);
      lane_v = '0; lane_need = '0; lane_store = '0;
    end


    // ================= T10（A-230/X-02）：跨段 2 MB 页取基址段属性 =========
    // sysmap：seg0 = [0x8000_0000,0x800F_FFFF] MEM；seg1 = [0x8010_0000,
    // 0x801F_FFFF] Device。2 MB 叶覆盖 0x8000_0000–0x801F_FFFF ⇒ 跨段；
    // **页内两个 VA 都必须拿到基址段（MEM，cacheable）属性**——期望行为（A-230），
    // 且命中零拍（无慢路径）。
    begin
      logic [VA_W-1:0] va_s0, va_s1;
      logic [PA_W-1:0] pa_s0, pa_s1;
      pa_s0 = 40'h00_8000_1000;           // 段0 内
      pa_s1 = 40'h00_801A_0000;           // 段1 内（但取基址段属性）
      va_s0 = 39'h0000_0000_4100_1000;    // vpn={1,8,1}
      va_s1 = 39'h0000_0000_411A_0000;    // vpn={1,8,0x1A0}（同 2 MB 页）
      // 2 MB 叶：L1[vpn1=8] -> PA 0x8000_0000
      wr_pte({L1, 12'h040}, mk_pte(28'h80000, 1, 1, 1, 0, 0, 1, 1, 2'd0));

      // ① 首击（走查 + 填充拍，attr = 基址段 MEM）
      xlate_one(0, va_s0, 1'b0, MMU_ACC_LOAD, 1'b1,
                ok_imm, ok, rpa, rfault, rcause, rtval, rattr);
      chk(!ok_imm, "T10 首击走查填充");
      chk(rpa == pa_s0, $sformatf("T10 段0 PA（got %h）", rpa));
      chk(rattr[5] == 1'b1 && rattr[3] == 1'b0,
          $sformatf("T10 attr=cacheable（got %b）", rattr));
      c_str++;

      // ② 同项换 VA：零拍命中，仍取基址段属性（A-230 关键断言）
      begin
        int w;
        @(negedge clk);
        lane_v[0] = 1'b1; lane_need[0] = 1'b1;
        lane_va[0] = va_s1; lane_store[0] = 1'b0; lane_acc[0] = MMU_ACC_LOAD;
        #0.2;
        ok_imm = xok[0];
        chk(ok_imm, "T10 跨段页命中零拍（无慢路径）");
        w = 0;
        while (!xok[0] && w < 64) begin @(negedge clk); #0.2; w++; end
        chk(xpa[0] == pa_s1, $sformatf("T10 段1 PA（got %h）", xpa[0]));
        chk(xattr[0][5] == 1'b1 && xattr[0][3] == 1'b0,
            $sformatf("T10 hi-VA takes BASE-seg attr（got %b）", xattr[0]));
        @(negedge clk);
        lane_v[0] = 1'b0; lane_need[0] = 1'b0;
        c_str += 2;
      end

      // ③ 双 lane 并行命中（端口 0/1 同拍，属性各取基址段）
      begin
        bit imm0, imm1;
        @(negedge clk);
        lane_v = 2'b11; lane_need = 2'b11;
        lane_va = {va_s1, va_s0};
        lane_store = 2'b00;
        lane_acc = {MMU_ACC_LOAD, MMU_ACC_LOAD};
        #0.2;
        imm0 = xok[0]; imm1 = xok[1];
        chk(imm0 && imm1, "T10 双 lane 同拍命中");
        chk(xpa[0] == pa_s0 && xpa[1] == pa_s1, "T10 双 lane PA 互不串扰");
        chk(xattr[0][5] == 1'b1 && xattr[1][5] == 1'b1, "T10 双 lane 都取基址段 cacheable");
        @(negedge clk);
        lane_v = '0; lane_need = '0;
        c_str += 2;
      end

      // ④ 响应收支：每端口 resp 脉冲数 == 受理数（无重复、无丢失）
      begin
        int acc0, rsp0;
        acc0 = 0; rsp0 = 0;
        for (int c = 0; c < 40; c++) begin
          @(negedge clk);
          if (dtlb_req_valid[0] && dtlb_req_ready[0]) acc0++;
          if (dtlb_resp_valid[0]) rsp0++;
        end
        chk(acc0 == rsp0, $sformatf("T10 端口0 受理%0d = 响应%0d（无重复/丢失）", acc0, rsp0));
        c_str++;
      end
    end

    chk(!parity_err, "no parity error");

    // CASE 行按现有 TB 的口径逐项打印（run.sh 的 `^CASE name=<n>$` 正则）
    $display("CASE xlate=%0d", c_xlate);
    $display("CASE attr=%0d", c_attr);
    $display("CASE perm=%0d", c_perm);
    $display("CASE parallel=%0d", c_par);
    $display("CASE bare=%0d", c_bare);
    $display("CASE straddle=%0d", c_str);
    $display("CASE pte_reads=%0d", reads);
    $display("TB dtlb_lsu: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #900000;
    $display("TB dtlb_lsu: TIMEOUT");
    $display("TB dtlb_lsu: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

  initial begin
    sysmap_wr = 1'b0;   // I-330：单元 TB 不测 sysmap 重写 flush
  end

endmodule
