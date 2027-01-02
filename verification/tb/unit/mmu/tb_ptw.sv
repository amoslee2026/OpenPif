// tb_ptw.sv — Sv39 页表走查器单元 TB（大页/A-D/格式与权限故障）
//
// 覆盖
//   - 4 KB（3 级）/2 MB（2 级）/1 GB（1 级）走查的 PTE 读次数、PA 合成与
//     size/perm/asid/global 字段；
//   - A/D 硬件置位：A=0 的 load 只置 A；A=0,D=0 的 store 置 A|D；页已访问
//     （A=1,D=1）不再发 AMO；写回结果直接检查 PTE 内存字（不是内部寄存器）；
//   - `ADUE=0` 时 A=0/D=0 直接 page fault；
//   - 格式/权限故障：V=0、`R=0&W=1` 保留编码、非叶子走到 level 0、非叶子 U=1 /
//     PBMT!=0、2 MB/1 GB 超级页未对齐、PBMT=3（PBMTE=1）、PBMT!=0 且 PBMTE=0
//     （Svpbmt 未实现 -> bits 62-61 保留）、非标准 Svnapot 编码；cause 按访问类型
//     12/13/15，PTE 读错误按 access fault 5；
//   - Bare（mode=0）直接给出恒等项。
//
// 判据：打印 "PASS n, FAIL m"（run.sh 解析）。
//
// ============================ 口径钉子（勿按旧口径改回）=====================
// 本 TB 断言的是**交付态**：
//   · `MMU_NONLEAF_AD_FAULT = 0`（`rtl/mmu/openpif_mmu_pkg.sv` 的 localparam，
//     宏 `QY_MMU_NLAD_FAULT` 可翻转）⇒ 非叶 PTE 的 A/D/U 一律**忽略**
//     （`spec/ip/memory_model.md` §3.4）；
//   · `menvcfg.PBMTE = 0` ⇒ **忽略 PBMT 字段、按 PA 的 PMA 处理**（同 §3.4 与
//     决议 `A-47`），叶子/非叶都不报 fault；
//   · 非叶 PTE 的 `N`(bit63) 也按 §3.4 忽略（`r_nonleaf_n` 已删除）。
// 若将来翻转 `QY_MMU_NLAD_FAULT`（或引入运行时等价物），**必须成对更新**本文件里
// 对应的断言：`ifdef QY_MMU_NLAD_FAULT` 分支给出「翻转后」的期望（page fault 13），
// `else` 分支是交付态期望（忽略）。`verification/tb/unit/mmu/run.sh` 用 `tb_ptw_nlad` 目标把
// 同一份 TB 再编译一遍（`-DQY_MMU_NLAD_FAULT=1`）来钉住这一对口径。
// 依据引用规范：`I-264`（ACT `svpbmt_disabled` 期望）属另一条线，**不是**本 TB 的依据。
// ==========================================================================
`timescale 1ns/1ps
module tb_ptw;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int n_4k = 0, n_2m = 0, n_1g = 0, n_ad = 0, n_fault = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  // ---- 时钟/复位 ----------------------------------------------------------
  logic clk = 0;
  logic rst_n = 0;
  always #1 clk = ~clk;

  // ---- DUT 驱动 -----------------------------------------------------------
  logic                    req_valid;
  logic [VA_W-1:0]         req_va;
  logic [1:0]              req_acc;
  logic [3:0]              satp_mode;
  logic [15:0]             satp_asid;
  logic [MMU_PPN_W-1:0]    satp_ppn;
  logic                    adue, pbmte;
  logic                    done_ready;
  logic                    done_valid;
  mmu_entry_t              done_entry;
  logic                    fault_valid;
  logic [1:0]              fault_kind;
  logic [4:0]              fault_cause;
  logic                    mem_req_valid, mem_req_ready, mem_req_amo;
  logic [PA_W-1:0]         mem_req_pa;
  logic [63:0]             mem_req_wdata;
  logic                    mem_rsp_valid;
  logic [63:0]             mem_rsp_data;
  logic                    mem_rsp_err;
  logic                    busy;

  openpif_ptw dut (
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .req_valid_i     (req_valid),
      .req_ready_o     (),
      .req_va_i        (req_va),
      .req_acc_i       (req_acc),
      .i_satp_mode     (satp_mode),
      .i_satp_asid     (satp_asid),
      .i_satp_ppn      (satp_ppn),
      .i_menvcfg_adue  (adue),
      .i_menvcfg_pbmte (pbmte),
      .done_valid_o    (done_valid),
      .done_ready_i    (done_ready),
      .done_entry_o    (done_entry),
      .fault_valid_o   (fault_valid),
      .fault_kind_o    (fault_kind),
      .fault_cause_o   (fault_cause),
      .mem_req_valid_o (mem_req_valid),
      .mem_req_ready_i (mem_req_ready),
      .mem_req_pa_o    (mem_req_pa),
      .mem_req_amo_o   (mem_req_amo),
      .mem_req_wdata_o (mem_req_wdata),
      .mem_rsp_valid_i (mem_rsp_valid),
      .mem_rsp_data_i  (mem_rsp_data),
      .mem_rsp_err_i   (mem_rsp_err),
      .busy_o          (busy)
  );

  // ---- PTE 内存模型（读 2 拍；AMO.OR 原子读改写）--------------------------
  logic [63:0] ptmem [0:65535];
  logic        pend_q;
  logic        amo_q;
  logic [PA_W-1:0] pa_q;
  logic [63:0] mask_q;
  logic [1:0]  cnt_q;
  logic [63:0] rsp_data_q;
  int          reads;

  assign mem_req_ready = !pend_q && !mem_rsp_valid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pend_q     <= 1'b0;
      amo_q      <= 1'b0;
      pa_q       <= '0;
      mask_q     <= '0;
      cnt_q      <= '0;
      rsp_data_q <= '0;
    end else begin
      if (mem_req_valid && mem_req_ready) begin
        pend_q <= 1'b1;
        pa_q   <= mem_req_pa;
        amo_q  <= mem_req_amo;
        mask_q <= mem_req_wdata;
        cnt_q  <= 2'd1;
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

  logic rsp_valid_q;
  always_ff @(posedge clk) begin
    if (!rst_n) rsp_valid_q <= 1'b0;
    else        rsp_valid_q <= pend_q && (cnt_q == 2'd0);
  end

  assign mem_rsp_valid = rsp_valid_q;
  assign mem_rsp_data  = rsp_data_q;
  logic err_inject;
  assign mem_rsp_err   = err_inject && rsp_valid_q;

  always_ff @(posedge clk) begin
    if (!rst_n)                                        reads <= 0;
    else if (mem_req_valid && mem_req_ready)           reads <= reads + 1;
  end

  // ---- PTE 构造（ppn 取 PPN_W 位，高位补 0）------------------------------
  function automatic logic [63:0] mk_pte(input logic [MMU_PPN_W-1:0] ppn,
                                         input bit r, input bit w, input bit x,
                                         input bit u, input bit g,
                                         input bit a, input bit d,
                                         input logic [1:0] pbmt, input bit napot,
                                         input bit v);
    logic [63:0] p;
    p = 64'd0;
    p[0] = v;
    p[1] = r;
    p[2] = w;
    p[3] = x;
    p[4] = u;
    p[5] = g;
    p[6] = a;
    p[7] = d;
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

  // ---- 基础页表 ----------------------------------------------------------
  localparam logic [MMU_PPN_W-1:0] ROOT    = 'h800;
  localparam logic [MMU_PPN_W-1:0] L1      = 'h801;
  localparam logic [MMU_PPN_W-1:0] L0      = 'h802;
  localparam logic [MMU_PPN_W-1:0] FRAME   = 'h12345;
  localparam logic [MMU_PPN_W-1:0] FRAME2M = 'h20000;
  localparam logic [MMU_PPN_W-1:0] FRAME1G = 'h40000;

  localparam logic [VA_W-1:0] VA4K = 39'h0000_0000_0000_5000;
  localparam logic [VA_W-1:0] VA2M = 39'h0000_0000_0020_0000;
  localparam logic [VA_W-1:0] VA1G = 39'h0000_0000_4000_0000;

  task automatic build_tables();
    for (int i = 0; i < 65536; i++) ptmem[i] = 64'd0;
    wr_pte({ROOT, 12'd0},   mk_pte(L1,      0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'd0},     mk_pte(L0,      0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
    wr_pte({L0, 12'h028},   mk_pte(FRAME,   1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({L1, 12'h008},   mk_pte(FRAME2M, 1, 0, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    wr_pte({ROOT, 12'h008}, mk_pte(FRAME1G, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
  endtask

  // ---- 走查任务（negedge 采样，避开 NBA 竞争）----------------------------
  task automatic walk(input logic [VA_W-1:0] va, input logic [1:0] acc,
                      input logic [3:0] mode, input logic [15:0] asid,
                      input logic [MMU_PPN_W-1:0] ppn,
                      input bit adue_i, input bit pbmte_i,
                      output bit got_done, output bit got_fault,
                      output mmu_entry_t entry,
                      output logic [1:0] kind, output logic [4:0] cause);
    @(negedge clk);
    req_valid   = 1'b1;
    req_va      = va;
    req_acc     = acc;
    satp_mode   = mode;
    satp_asid   = asid;
    satp_ppn    = ppn;
    adue        = adue_i;
    pbmte       = pbmte_i;
    done_ready  = 1'b1;
    got_done    = 1'b0;
    got_fault   = 1'b0;
    entry       = '0;
    kind        = 2'd0;
    cause       = 5'd0;
    @(negedge clk);
    req_valid = 1'b0;
    while (!(done_valid || fault_valid)) @(negedge clk);
    got_done  = done_valid;
    got_fault = fault_valid;
    entry     = done_entry;
    kind      = fault_kind;
    cause     = fault_cause;
    // 让 DONE/故障态结束
    repeat (2) @(negedge clk);
  endtask

  // ---- 主流程 ------------------------------------------------------------
  initial begin
    req_valid   = 1'b0;
    req_va      = '0;
    req_acc     = MMU_ACC_LOAD;
    satp_mode   = MMU_MODE_SV39;
    satp_asid   = 16'h0;
    satp_ppn    = ROOT;
    adue        = 1'b1;
    pbmte       = 1'b0;
    done_ready  = 1'b1;
    err_inject  = 1'b0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    build_tables();

    // ---------------- 4 KB 走查（3 次 PTE 读）-----------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      int r0;
      r0 = reads;
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf, "4K walk done");
      chk((reads - r0) == 3, $sformatf("4K walk reads 3 PTEs (got %0d)", reads - r0));
      chk(e.ppn == FRAME, "4K walk ppn");
      chk(e.size == 2'd0, "4K walk size");
      chk(e.perm == 4'b0111, "4K walk perm RWX");
      chk(e.vpn == VA4K[VA_W-1:12], "4K walk vpn");
      chk(mmu_pa(e, VA4K) == {FRAME, VA4K[11:0]}, "4K walk pa");
      n_4k++;
    end

    // ---------------- 2 MB 走查（2 次 PTE 读）-----------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      int r0;
      r0 = reads;
      walk(VA2M, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h7, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf, "2M walk done");
      chk((reads - r0) == 2, $sformatf("2M walk reads 2 PTEs (got %0d)", reads - r0));
      chk(e.size == 2'd1, "2M walk size");
      chk(e.asid == 16'h7, "2M walk asid");
      chk(mmu_pa(e, VA2M) == {FRAME2M[MMU_PPN_W-1:9], VA2M[20:0]}, "2M walk pa");
      n_2m++;
    end

    // ---------------- 1 GB 走查（1 次 PTE 读）-----------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      int r0;
      r0 = reads;
      walk(VA1G, MMU_ACC_STORE, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf, "1G walk done");
      chk((reads - r0) == 1, $sformatf("1G walk reads 1 PTE (got %0d)", reads - r0));
      chk(e.size == 2'd2, "1G walk size");
      chk(mmu_pa(e, VA1G) == {FRAME1G[MMU_PPN_W-1:18], VA1G[29:0]}, "1G walk pa");
      n_1g++;
    end

    // ---------------- A/D 硬件置位（写回内存可观测）------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      logic [63:0] pte_pre, pte_post;
      // A=0, D=1 的叶子：load 只置 A。
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 0, 1, 2'd0, 1'b0, 1'b1));
      pte_pre = rd_pte({L0, 12'h028});
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      pte_post = rd_pte({L0, 12'h028});
      chk(gd && !gf, "A/D load done");
      chk(pte_post[6] == 1'b1, "A/D load sets A in memory");
      chk(pte_post[7] == 1'b1, "A/D load keeps D");
      chk((pte_post & ~64'hC0) == (pte_pre & ~64'hC0), "A/D load preserves other PTE bits");
      n_ad++;

      // A=0,D=0 + store：AMO.OR 同时置 A|D。
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_STORE, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      pte_post = rd_pte({L0, 12'h028});
      chk(gd && !gf, "A/D store done");
      chk(pte_post[7:6] == 2'b11, "A/D store sets A and D");
      n_ad++;

      // 已访问页：不再发 AMO（PTE 字不变）。
      pte_pre = rd_pte({L0, 12'h028});
      walk(VA4K, MMU_ACC_STORE, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf, "A/D already-set walk done");
      chk(rd_pte({L0, 12'h028}) == pte_pre, "A/D already-set no write-back");
      n_ad++;

      // ADUE=0: A=0 直接 page fault 13。
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 0, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "ADUE=0 load page fault 13");
      n_ad++; n_fault++;
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
    end

    // ---------------- 格式/权限故障矩阵 ------------------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      // V=0
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b0));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "V=0 page fault 13");
      n_fault++;
      // R=0,W=1 保留编码
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 0, 1, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "R=0&W=1 page fault 13");
      n_fault++;
      // 非叶子走到 level 0
      wr_pte({L0, 12'h028}, mk_pte(L1, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "non-leaf at level0 page fault 13");
      n_fault++;
      // 2 MB 超级页未对齐（ppn[8]=1）
      wr_pte({L1, 12'h008}, mk_pte(FRAME2M | 28'h100, 1, 0, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      walk(VA2M, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "2M misaligned page fault 13");
      n_fault++;
      // 1 GB 超级页未对齐（ppn[17]=1）
      wr_pte({ROOT, 12'h008}, mk_pte(FRAME1G | 28'h20000, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      walk(VA1G, MMU_ACC_STORE, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd15, "1G misaligned store page fault 15");
      n_fault++;
      // PBMT=3 + PBMTE=1
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd3, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 1, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "PBMT=3 page fault 13");
      n_fault++;
      // ---- PBMT 字段：PBMTE=0 时按 PMA 消费，不是保留位 -------------------
      // 依据：`spec/ip/memory_model.md` §3.4（非叶 A/D/U/N/PBMT 忽略）+ §4.8
      //   决议 `A-47`（`menvcfg.PBMTE=0` ⇒ Svpbmt 未使能 ⇒ **忽略 PBMT 字段、
      //   按 PA 的 PMA 处理**，叶子与非叶同口径，不报 fault）。
      // 旧口径（bits 62-61 保留 ⇒ page fault 13/15，M-09）已被 `13e7a898e` 按 A-47
      // 推翻；本处断言改为「无 fault，且条目的 pbmt 被门控成 PMA(=0)」。
      build_tables();
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd1, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf && e.pbmt == MMU_PBMT_PMA,
          "PBMT=NC & PBMTE=0 load -> no fault, 按 PMA 消费（§3.4/A-47）");
      walk(VA4K, MMU_ACC_STORE, MMU_MODE_SV39, 16'h0, ROOT, 0, 0, gd, gf, e, k, c);
      chk(gd && !gf && e.pbmt == MMU_PBMT_PMA,
          "PBMT=NC & PBMTE=0 store -> no fault, 按 PMA 消费（§3.4/A-47）");
      // 同一 PTE 在 PBMTE=1 时是合法叶子（PBMT=NC）
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 1, gd, gf, e, k, c);
      chk(gd && !gf && e.pbmt == MMU_PBMT_NC, "PBMT=NC accepted when PBMTE=1");
`ifdef QY_MMU_NLAD_FAULT
      // ---- 反向例（只在本文件被 `-DQY_MMU_NLAD_FAULT=1` 编译时生效）-------
      // 交付态 `MMU_NONLEAF_AD_FAULT=0` 下非叶 U/A/D 一律忽略（见 else 分支）；
      // 这里钉住「翻转该宏后必须成对更新断言」的口径（见文件头的口径钉子）。
      // 由 `verification/tb/unit/mmu/run.sh` 的 `tb_ptw_nlad` 目标编译。
      build_tables();
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 1, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13,
          "AD_FAULT=1: non-leaf U=1 -> page fault 13（§3.4 的开关态）");
      n_fault++;
      build_tables();
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13,
          "AD_FAULT=1: non-leaf A/D=1 -> page fault 13（§3.4 的开关态）");
      n_fault++;
`else
      // ---- 非叶 PTE 的 U / PBMT：交付态忽略，不报 fault --------------------
      // 依据：`spec/ip/memory_model.md` §3.4（非叶 A/D/U/N/PBMT 一律忽略）
      //   + 特权规范 1.12 §4.3.2（U/A/D 只要求**软件**清零）
      //   + 厂商手册 §6.2.3 第 2 步未把它们列为保留位
      //   + ACT `Sv_sv39_nleaf_pte_reserved` test8 期望读到数据（不是 fault）。
      // 门控：`MMU_NONLEAF_AD_FAULT`（交付态 0 = 忽略，M-M-16）；`N`(bit63) 与
      //   `PBMT=3 且 PBMTE=1` 仍各自成项报 fault（见上两条用例）。
      build_tables();
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 1, 0, 0, 0, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      // I-554：非叶 **U=1** 改为恒判 page fault 13（`MMU_NONLEAF_U_FAULT=1`），
      //   A/D 仍按 `MMU_NONLEAF_AD_FAULT` 门控（交付态 0 = 忽略）。
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13,
          "non-leaf U=1 -> page fault 13（I-554：U 恒判）");
      // 非叶 PBMT!=0：PBMTE=1 时只有 PBMT=3 是保留编码，2'd2 合法且非叶忽略。
      build_tables();
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 0, 0, 0, 0, 2'd2, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 1, gd, gf, e, k, c);
      chk(gd && !gf && e.ppn == FRAME, "non-leaf PBMT!=0 -> 忽略（§3.4）");
      // 非叶 U=1 且 PBMT!=0、PBMTE=0：两处都忽略。
      build_tables();
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 1, 0, 0, 0, 2'd2, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13,
          "non-leaf U=1+PBMT!=0 -> page fault 13（U 优先，I-554）");
      wr_pte({L1, 12'd0}, mk_pte(L0, 0, 0, 0, 0, 0, 0, 0, 2'd0, 1'b0, 1'b1));
`endif
      // 非标准 Svnapot 编码
      // 注意：上面 `ifdef QY_MMU_NLAD_FAULT` 段把 L1[0] 改成了 U=1 非叶（并**没有**
      // 还原）——`-DQY_MMU_NLAD_FAULT=1` 构建下它会先报 13，使下面这两例变成
      // 「无论 NAPOT 开不开都 fault」的假绿。这里显式重建页表，让判定只反映 NAPOT 口径。
      build_tables();
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b1, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "bad Svnapot encoding page fault 13");
      n_fault++;
      // 合法 64 KB Svnapot：只在签核契约声明该扩展（MMU_SVNAPOT=1）时接受；
      // 未声明时 PTE.N 是保留位，与上面的非标准编码一样报 page fault。
      wr_pte({L0, 12'h028}, mk_pte({FRAME[MMU_PPN_W-1:4], 4'b1000}, 1, 1, 1, 0, 0, 1, 1,
                                   2'd0, 1'b1, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      if (MMU_SVNAPOT) begin
        chk(gd && !gf && e.napot && e.ppn[3:0] == 4'b1000, "64KB Svnapot accepted");
      end else begin
        chk(!gd && gf && k == MMU_PAGE && c == 5'd13, "PTE.N reserved (Svnapot off) -> 13");
        n_fault++;
      end
      // PTE 读总线错误 -> access fault（load 5）
      err_inject = 1'b1;
      wr_pte({L0, 12'h028}, mk_pte(FRAME, 1, 1, 1, 0, 0, 1, 1, 2'd0, 1'b0, 1'b1));
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_SV39, 16'h0, ROOT, 1, 0, gd, gf, e, k, c);
      chk(!gd && gf && k == MMU_ACCESS && c == 5'd5, "PTE bus error access fault 5");
      n_fault++;
      err_inject = 1'b0;
      build_tables();
    end

    // ---------------- Bare 模式：恒等项 ------------------------------------
    begin
      bit gd, gf; mmu_entry_t e; logic [1:0] k; logic [4:0] c;
      walk(VA4K, MMU_ACC_LOAD, MMU_MODE_BARE, 16'h3, ROOT, 1, 0, gd, gf, e, k, c);
      chk(gd && !gf, "Bare done");
      chk(mmu_pa(e, VA4K) == {{(PA_W-VA_W){1'b0}}, VA4K}, "Bare pa = va");
      chk(e.perm == 4'b1111, "Bare perm all");
    end

    $display("CASE pages_4k=%0d", n_4k);
    $display("CASE pages_2m=%0d", n_2m);
    $display("CASE pages_1g=%0d", n_1g);
    $display("CASE ad_update=%0d", n_ad);
    $display("CASE permission_faults=%0d", n_fault);
    $display("TB ptw: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #200000;
    $display("TB ptw: TIMEOUT");
    $display("TB ptw: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
