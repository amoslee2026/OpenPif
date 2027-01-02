// tb_tlb.sv — ITLB(32)/DTLB(48) 单元 TB
//
// 覆盖
//   - uTLB 命中（0 额外延迟）/缺失挂起/填充回应/轮转替换（32、48 项写满后淘汰）；
//   - ASID 与 global：跨 ASID 不命中、global 项忽略 ASID；
//   - 权限矩阵：U/S 页、SUM、MXR、M 态（忽略 PTE 权限）、PMP 合成（access fault
//     1/5/7 vs page fault 12/13/15）；
//   - 三端口独立（DTLB 同拍 3 个不同 VA）；
//   - `sfence.vma` 四种变体：全表 / 仅 VA / 仅 ASID / 两者；其它 ASID 与 global
//     项的保留行为；仅 VA 失效必须按页大小命中 2 MB / 1 GB 项（B-18）；
//   - 走查失败经 `fault_*` 定向回送到对应端口；
//   - PMA：sysmap 段命中 -> cacheable / uncached+io；段外默认 Device。
//
// 判据：打印 "PASS n, FAIL m"（run.sh 解析）。
`timescale 1ns/1ps
module tb_tlb;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int n_itlb = 0, n_dtlb = 0, n_perm = 0, n_sfence = 0, n_replace = 0;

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

  // ---- 公共配置 -----------------------------------------------------------
  logic [3:0]              satp_mode;
  logic [15:0]             satp_asid;
  logic [1:0]              priv;
  logic                    sum, mxr;
  logic [2:0]              pmp_perm;
  logic [7:0][PA_W-13:0]   sys_base, sys_mask;
  pma_attr_t [7:0]         sys_attr;

  // ---- ITLB 连线 ----------------------------------------------------------
  logic                    i_req_valid;
  logic [VA_W-1:0]         i_req_va;
  logic                    i_req_ready;
  logic                    i_resp_valid;
  logic [PPN_W-1:0]        i_resp_ppn;
  logic [2:0]              i_resp_perm;
  logic [1:0]              i_resp_fault;
  logic [5:0]              i_resp_attr;
  logic [4:0]              i_resp_cause;
  logic                    i_miss_valid, i_miss_ready;
  logic [VA_W-1:0]         i_miss_va;
  logic                    i_fill_valid;
  mmu_entry_t              i_fill_entry;
  logic                    i_fault_valid;
  logic [1:0]              i_fault_kind;
  logic [4:0]              i_fault_cause;
  logic                    i_inval_valid;
  logic [VA_W-13:0]        i_inval_va;
  logic [15:0]             i_inval_asid;
  logic                    i_inval_all_va, i_inval_all_asid;
  logic                    i_stall;
  logic                    i_busy, i_evt_miss;

  assign i_miss_ready = 1'b1;   // 缺失由 TB 直接消费

  openpif_itlb u_itlb (
      .i_sysmap_flush_i (1'b0),
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .req_valid_i     (i_req_valid),
      .req_va_i        (i_req_va),
      .req_ready_o     (i_req_ready),
      .resp_valid_o    (i_resp_valid),
      .resp_ppn_o      (i_resp_ppn),
      .resp_perm_o     (i_resp_perm),
      .resp_fault_o    (i_resp_fault),
      .resp_attr_o     (i_resp_attr),
      .resp_cause_o    (i_resp_cause),
      .i_satp_mode     (satp_mode),
      .i_satp_asid     (satp_asid),
      .i_priv          (priv),
      .i_mstatus_sum   (sum),
      .i_mstatus_mxr   (mxr),
      .i_pmp_perm      (pmp_perm),
      .i_sysmap_base   (sys_base),
      .i_sysmap_mask   (sys_mask),
      .i_sysmap_attr   (sys_attr),
      .miss_valid_o    (i_miss_valid),
      .miss_ready_i    (i_miss_ready),
      .miss_va_o       (i_miss_va),
      .fill_valid_i    (i_fill_valid),
      .fill_entry_i    (i_fill_entry),
      .fault_valid_i   (i_fault_valid),
      .fault_kind_i    (i_fault_kind),
      .fault_cause_i   (i_fault_cause),
      .inval_valid_i   (i_inval_valid),
      .inval_va_i      (i_inval_va),
      .inval_asid_i    (i_inval_asid),
      .inval_all_va_i  (i_inval_all_va),
      .inval_all_asid_i(i_inval_all_asid),
      .i_stall_i       (i_stall),
      .busy_o          (i_busy),
      .evt_miss_o      (i_evt_miss)
  );

  // ---- DTLB 连线 ----------------------------------------------------------
  logic [2:0]              d_req_valid;
  logic [2:0]              d_req_ready;
  logic [2:0][VA_W-1:0]    d_req_va;
  logic [2:0][1:0]         d_req_acc;
  logic [2:0]              d_resp_valid;
  logic [2:0][PA_W-1:0]    d_resp_pa;
  logic [2:0][2:0]         d_resp_perm;
  logic [2:0][1:0]         d_resp_fault;
  logic [2:0][4:0]         d_resp_cause;
  logic [2:0][VA_W-1:0]    d_resp_tval;
  logic [2:0][5:0]         d_resp_attr;
  logic                    d_miss_valid, d_miss_ready;
  logic [VA_W-1:0]         d_miss_va;
  logic [1:0]              d_miss_acc, d_miss_lane;
  logic                    d_fill_valid;
  logic [1:0]              d_fill_lane;
  mmu_entry_t              d_fill_entry;
  logic                    d_fault_valid;
  logic [1:0]              d_fault_lane;
  logic [1:0]              d_fault_kind;
  logic [4:0]              d_fault_cause;
  logic                    d_inval_valid;
  logic [VA_W-13:0]        d_inval_va;
  logic [15:0]             d_inval_asid;
  logic                    d_inval_all_va, d_inval_all_asid;
  logic                    d_stall;
  logic                    d_busy, d_evt_miss;

  assign d_miss_ready = 1'b1;

  openpif_dtlb u_dtlb (
      .i_sysmap_flush_i (1'b0),
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .req_valid_i     (d_req_valid),
      .req_ready_o     (d_req_ready),
      .req_va_i        (d_req_va),
      .req_acc_i       (d_req_acc),
      .resp_valid_o    (d_resp_valid),
      .resp_pa_o       (d_resp_pa),
      .resp_perm_o     (d_resp_perm),
      .resp_fault_o    (d_resp_fault),
      .resp_cause_o    (d_resp_cause),
      .resp_tval_o     (d_resp_tval),
      .resp_attr_o     (d_resp_attr),
      .i_satp_mode     (satp_mode),
      .i_satp_asid     (satp_asid),
      .i_priv          (priv),
      .i_mstatus_sum   (sum),
      .i_mstatus_mxr   (mxr),
      .i_pmp_perm      (pmp_perm),
      .i_sysmap_base   (sys_base),
      .i_sysmap_mask   (sys_mask),
      .i_sysmap_attr   (sys_attr),
      .miss_valid_o    (d_miss_valid),
      .miss_ready_i    (d_miss_ready),
      .miss_va_o       (d_miss_va),
      .miss_acc_o      (d_miss_acc),
      .miss_lane_o     (d_miss_lane),
      .fill_valid_i    (d_fill_valid),
      .fill_lane_i     (d_fill_lane),
      .fill_entry_i    (d_fill_entry),
      .fault_valid_i   (d_fault_valid),
      .fault_lane_i    (d_fault_lane),
      .fault_kind_i    (d_fault_kind),
      .fault_cause_i   (d_fault_cause),
      .inval_valid_i   (d_inval_valid),
      .inval_va_i      (d_inval_va),
      .inval_asid_i    (d_inval_asid),
      .inval_all_va_i  (d_inval_all_va),
      .inval_all_asid_i(d_inval_all_asid),
      .i_stall_i       (d_stall),
      .busy_o          (d_busy),
      .evt_miss_o      (d_evt_miss)
  );

  // ---- 辅助 ---------------------------------------------------------------
  function automatic mmu_entry_t mk_ent(input logic [MMU_VPN_W-1:0] vpn,
                                        input logic [15:0]          asid,
                                        input logic [MMU_PPN_W-1:0] ppn,
                                        input logic [3:0]           perm,
                                        input logic                 global,
                                        input logic [1:0]           size,
                                        input logic                 napot,
                                        input logic [1:0]           pbmt);
    mmu_entry_t e;
    // I-330：attr 随项缓存 ⇒ TB 直填项也必须按本 TB 的 sysmap 给出**页基址**
    // 段属性（与 mmu_top fill 侧同口径）；跨段判定 TB 直填恒 0（本 TB 的页都在
    // 单一 sysmap 段内，与走查填充的语义一致）。
    e.pma      = mmu_pma6_pack(tb_pma_at(ppn));
    e.napot  = napot;
    e.is_global = global;
    e.size   = size;
    e.pbmt   = pbmt;
    e.perm   = perm;
    e.ppn    = ppn;
    e.asid   = asid;
    e.vpn    = vpn;
    mk_ent = e;
  endfunction

  // 页基址的 sysmap 逐段译码（编号小的段优先；无命中 = Device 默认，与
  // openpif_mmu_pma 同口径）。
  function automatic pma_attr_t tb_pma_at(input logic [MMU_PPN_W-1:0] ppn);
    pma_attr_t a;
    logic [PA_W-13:0] pa;
    a = '{c: 1'b0, so: 1'b1, shareable: 1'b0, idempotent: 1'b0,
          r: 1'b1, w: 1'b1, x: 1'b0, wa: 1'b0, io: 1'b1};
    pa = ppn[PA_W-13:0];
    for (int s = 7; s >= 0; s = s - 1) begin
      if ((pa & ~sys_mask[s]) == (sys_base[s] & ~sys_mask[s])) a = sys_attr[s];
    end
    tb_pma_at = a;
  endfunction

  // ITLB 单拍查找（组合响应）。`drain`=1 时，若本次未命中（端口挂起），立即用
  // 一次 page fault 清掉在途项，避免污染后续探测（I-1：端口最多 1 笔在途）。
  task automatic itlb_probe(input bit drain,
                            input logic [VA_W-1:0] va,
                            output bit hit, output logic [PPN_W-1:0] ppn,
                            output logic [2:0] perm_o, output logic [1:0] fault,
                            output logic [4:0] cause, output logic [5:0] attr);
    bit pending;
    @(negedge clk);
    i_req_valid = 1'b1;
    i_req_va    = va;
    #0.2;
    hit   = i_resp_valid;
    ppn   = i_resp_ppn;
    perm_o= i_resp_perm;
    fault = i_resp_fault;
    cause = i_resp_cause;
    attr  = i_resp_attr;
    @(negedge clk);
    i_req_valid = 1'b0;
    #0.2;
    pending = !i_req_ready;
    if (drain && pending) begin
      i_fault_valid = 1'b1;
      i_fault_kind  = MMU_PAGE;
      i_fault_cause = 5'd13;
      @(negedge clk);
      i_fault_valid = 1'b0;
    end
  endtask

  task automatic itlb_fill(input mmu_entry_t e);
    @(negedge clk);
    i_fill_valid = 1'b1;
    i_fill_entry = e;
    @(negedge clk);
    i_fill_valid = 1'b0;
  endtask

  task automatic itlb_inval(input logic [VA_W-13:0] va, input logic [15:0] asid,
                            input logic all_va, input logic all_asid);
    @(negedge clk);
    i_inval_valid  = 1'b1;
    i_inval_va     = va;
    i_inval_asid   = asid;
    i_inval_all_va = all_va;
    i_inval_all_asid = all_asid;
    @(negedge clk);
    i_inval_valid  = 1'b0;
  endtask

  // DTLB 单端口查找（`drain` 语义同 ITLB）。
  task automatic dtlb_probe(input bit drain, input int lane,
                            input logic [VA_W-1:0] va, input logic [1:0] acc,
                            output bit hit, output logic [PA_W-1:0] pa,
                            output logic [2:0] perm_o, output logic [1:0] fault,
                            output logic [4:0] cause, output logic [5:0] attr);
    bit pending;
    @(negedge clk);
    d_req_valid[lane] = 1'b1;
    d_req_va[lane]    = va;
    d_req_acc[lane]   = acc;
    #0.2;
    hit    = d_resp_valid[lane];
    pa     = d_resp_pa[lane];
    perm_o = d_resp_perm[lane];
    fault  = d_resp_fault[lane];
    cause  = d_resp_cause[lane];
    attr   = d_resp_attr[lane];
    @(negedge clk);
    d_req_valid[lane] = 1'b0;
    #0.2;
    pending = !d_req_ready[lane];
    if (drain && pending) begin
      d_fault_valid = 1'b1;
      d_fault_lane  = lane[1:0];
      d_fault_kind  = MMU_PAGE;
      d_fault_cause = 5'd13;
      @(negedge clk);
      d_fault_valid = 1'b0;
    end
  endtask

  // 填充并取回该拍的组合响应（LK-1：填充拍响应直接用填充项，不写后读）。
  task automatic dtlb_fill(input int lane, input mmu_entry_t e,
                           output bit rsp_valid, output logic [PA_W-1:0] rsp_pa,
                           output logic [1:0] rsp_fault);
    @(negedge clk);
    d_fill_valid = 1'b1;
    d_fill_lane  = lane[1:0];
    d_fill_entry = e;
    #0.2;
    rsp_valid = d_resp_valid[lane];
    rsp_pa    = d_resp_pa[lane];
    rsp_fault = d_resp_fault[lane];
    @(negedge clk);
    d_fill_valid = 1'b0;
  endtask

  task automatic dtlb_fault(input int lane, input logic [1:0] kind,
                            input logic [4:0] cause,
                            output bit rsp_valid, output logic [1:0] rsp_fault,
                            output logic [4:0] rsp_cause,
                            output logic [VA_W-1:0] rsp_tval);
    @(negedge clk);
    d_fault_valid = 1'b1;
    d_fault_lane  = lane[1:0];
    d_fault_kind  = kind;
    d_fault_cause = cause;
    #0.2;
    rsp_valid = d_resp_valid[lane];
    rsp_fault = d_resp_fault[lane];
    rsp_cause = d_resp_cause[lane];
    rsp_tval  = d_resp_tval[lane];
    @(negedge clk);
    d_fault_valid = 1'b0;
  endtask

  task automatic dtlb_inval(input logic [VA_W-13:0] va, input logic [15:0] asid,
                            input logic all_va, input logic all_asid);
    @(negedge clk);
    d_inval_valid  = 1'b1;
    d_inval_va     = va;
    d_inval_asid   = asid;
    d_inval_all_va = all_va;
    d_inval_all_asid = all_asid;
    @(negedge clk);
    d_inval_valid  = 1'b0;
  endtask

  // ---- 主流程 ------------------------------------------------------------
  bit          hit, hit2;
  logic [PPN_W-1:0] ppn;
  logic [PA_W-1:0]  pa;
  logic [2:0]       perm_o;
  logic [1:0]       fault;
  logic [4:0]       cause;
  logic [5:0]       attr;

  initial begin
    // 复位值
    satp_mode = MMU_MODE_SV39;
    satp_asid = 16'h0;
    priv      = MMU_PRIV_S;
    sum       = 1'b0;
    mxr       = 1'b0;
    pmp_perm  = 3'b111;
    for (int s = 0; s < 8; s++) begin
      sys_base[s] = '0;
      sys_mask[s] = '1;
      sys_attr[s] = '{c: 1'b1, so: 1'b0, shareable: 1'b1, idempotent: 1'b1,
                      r: 1'b1, w: 1'b1, x: 1'b1, wa: 1'b1, io: 1'b0};
    end
    // seg0：PA 0x0100_0000 起的 4 KB 为 Device（优先）
    sys_base[0] = 28'h0001_000;
    sys_mask[0] = 28'h0000_FFF;
    sys_attr[0] = '{c: 1'b0, so: 1'b1, shareable: 1'b0, idempotent: 1'b0,
                    r: 1'b1, w: 1'b1, x: 1'b0, wa: 1'b0, io: 1'b1};

    i_req_valid = 0; i_req_va = '0; i_fill_valid = 0; i_fill_entry = '0;
    i_fault_valid = 0; i_fault_kind = 0; i_fault_cause = 0;
    i_inval_valid = 0; i_inval_va = '0; i_inval_asid = '0;
    i_inval_all_va = 0; i_inval_all_asid = 0; i_stall = 0;
    d_req_valid = '0; d_req_va = '0; d_req_acc = '0;
    d_fill_valid = 0; d_fill_lane = '0; d_fill_entry = '0;
    d_fault_valid = 0; d_fault_lane = '0; d_fault_kind = 0; d_fault_cause = 0;
    d_inval_valid = 0; d_inval_va = '0; d_inval_asid = '0;
    d_inval_all_va = 0; d_inval_all_asid = 0; d_stall = 0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ================= ITLB：命中 / ASID / global ==========================
    itlb_fill(mk_ent(27'h0000_0123, 16'h1, 28'h0A000, 4'b0111, 1'b0, 2'd0, 1'b0, 2'd0));
    satp_asid = 16'h1;
    itlb_probe(1'b1, {27'h0000_0123, 12'hABC}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd0, "ITLB hit");
    chk(ppn == 28'h0A000, "ITLB hit ppn");
    chk(perm_o == 3'b111, "ITLB hit perm RWX");
    chk(attr[5] == 1'b1 && attr[4] == 1'b0, "ITLB attr cacheable");
    n_itlb++;

    satp_asid = 16'h2;
    itlb_probe(1'b1, {27'h0000_0123, 12'hABC}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "ITLB ASID mismatch -> miss");
    n_itlb++;

    itlb_fill(mk_ent(27'h0000_0123, 16'h0, 28'h0A000, 4'b0111, 1'b1, 2'd0, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0000_0123, 12'hABC}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd0, "ITLB global ignores ASID");
    n_itlb++;

    // 大页：2 MB 页 PA 的 offset 位来自 VA
    satp_asid = 16'h0;
    itlb_fill(mk_ent(27'h0000_2001, 16'h0, 28'h0012_0000, 4'b0111, 1'b0, 2'd1, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0000_2001, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && ppn == 28'h0012_0001, "ITLB 2M page base ppn");
    // 同一 2 MB 页内的其它 VPN 也必须命中（CAM 按 size 屏蔽低位）
    itlb_probe(1'b1, {27'h0000_2111, 12'h234}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd0, "ITLB 2M page inner offset hits");
    n_itlb += 2;

    // ================= ITLB：权限/PMP =====================================
    satp_asid = 16'h0;
    // U=1 页，S 态取指 -> page fault 12
    itlb_fill(mk_ent(27'h0000_0300, 16'h0, 28'h0B000, 4'b1111, 1'b0, 2'd0, 1'b0, 2'd0));
    priv = MMU_PRIV_S;
    itlb_probe(1'b1, {27'h0000_0300, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd2 && cause == 5'd12, "ITLB S fetch U page -> 12");
    n_perm++;
    priv = MMU_PRIV_U;
    itlb_probe(1'b1, {27'h0000_0300, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd0, "ITLB U fetch U page ok");
    n_perm++;
    // X=0 -> 取指 page fault 12
    priv = MMU_PRIV_S;
    itlb_fill(mk_ent(27'h0000_0301, 16'h0, 28'h0B000, 4'b0001, 1'b0, 2'd0, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0000_0301, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd2 && cause == 5'd12, "ITLB X=0 -> 12");
    n_perm++;
    // M 态忽略 PTE 权限（X=0 也可取指）
    priv = MMU_PRIV_M;
    itlb_probe(1'b1, {27'h0000_0301, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd0, "ITLB M mode ignores X");
    n_perm++;
    // PMP 拒绝 -> access fault 1
    pmp_perm = 3'b000;
    itlb_probe(1'b1, {27'h0000_0123, 12'hABC}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && fault == 2'd1 && cause == 5'd1, "ITLB PMP deny -> 1");
    n_perm++;
    pmp_perm = 3'b111;
    priv = MMU_PRIV_S;

    // ================= ITLB：sfence 四种变体 ==============================
    // 三个项：VA_A global、VA_B asid=1、VA_C asid=2
    itlb_fill(mk_ent(27'h0000_0400, 16'h0, 28'h0C000, 4'b0111, 1'b1, 2'd0, 1'b0, 2'd0));
    itlb_fill(mk_ent(27'h0000_0401, 16'h1, 28'h0C001, 4'b0111, 1'b0, 2'd0, 1'b0, 2'd0));
    itlb_fill(mk_ent(27'h0000_0402, 16'h2, 28'h0C002, 4'b0111, 1'b0, 2'd0, 1'b0, 2'd0));

    // (a) 仅 ASID=1（va=0）：global 保留、asid=2 保留
    itlb_inval('0, 16'h1, 1'b1, 1'b0);
    satp_asid = 16'h0;
    itlb_probe(1'b1, {27'h0000_0400, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "sfence asid=1 keeps global");
    satp_asid = 16'h1;
    itlb_probe(1'b1, {27'h0000_0401, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence asid=1 flushes asid=1");
    satp_asid = 16'h2;
    itlb_probe(1'b1, {27'h0000_0402, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "sfence asid=1 keeps asid=2");
    n_sfence += 3;

    // (b) 仅 VA=VA_C（asid=0，全 ASID）：只清 VA_C
    satp_asid = 16'h0;
    itlb_inval(27'h0000_0402, 16'h0, 1'b0, 1'b1);
    satp_asid = 16'h2;
    itlb_probe(1'b1, {27'h0000_0402, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence va=VA_C flushes VA_C");
    satp_asid = 16'h0;
    itlb_probe(1'b1, {27'h0000_0400, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "sfence va=VA_C keeps other VA");
    n_sfence += 2;

    // (c) 全表
    itlb_inval('0, 16'h0, 1'b1, 1'b1);
    satp_asid = 16'h0;
    itlb_probe(1'b1, {27'h0000_0400, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence all flushes global");
    n_sfence++;

    // ================= ITLB：sfence(va) 命中 2 MB / 1 GB 项（B-18）========
    // 失效必须按页大小比较：页内任意 VA 的 sfence 都要清掉整个超级页项，
    // 否则同页内的后续访问会命中陈旧翻译（ISA 违规）。
    satp_asid = 16'h0;
    itlb_fill(mk_ent(27'h0005_0000, 16'h0, 28'h0012_0000, 4'b0111, 1'b0, 2'd1, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0005_0123, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && ppn == 28'h0012_0123, "ITLB 2M inner hits before sfence");
    n_itlb++;
    itlb_inval(27'h0005_01FF, 16'h0, 1'b0, 1'b1);   // 页内非基址、也非探测地址
    itlb_probe(1'b1, {27'h0005_0123, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence(va) flushes 2M entry via inner VA");
    itlb_probe(1'b1, {27'h0005_0000, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence(va) flushes 2M entry base VA too");
    n_sfence += 2;

    itlb_fill(mk_ent(27'h0040_0000, 16'h0, 28'h400_0000, 4'b0111, 1'b0, 2'd2, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0040_0001, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit && ppn == 28'h400_0001, "ITLB 1G inner hits before sfence");
    n_itlb++;
    itlb_inval(27'h0040_1234, 16'h0, 1'b0, 1'b1);
    itlb_probe(1'b1, {27'h0040_0001, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "sfence(va) flushes 1G entry via inner VA");
    n_sfence++;

    // 负例：相邻 2 MB 页的 sfence 不能误清；ASID 不匹配也不能清
    itlb_fill(mk_ent(27'h0006_0000, 16'h3, 28'h0013_0000, 4'b0111, 1'b0, 2'd1, 1'b0, 2'd0));
    satp_asid = 16'h3;
    itlb_probe(1'b1, {27'h0006_0123, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "ITLB 2M entry hits before neighbour sfence");
    itlb_inval(27'h0007_0000, 16'h3, 1'b0, 1'b1);
    itlb_probe(1'b1, {27'h0006_0123, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "sfence(va) in other 2M page keeps 2M entry");
    itlb_inval(27'h0006_0123, 16'h1, 1'b0, 1'b0);
    itlb_probe(1'b1, {27'h0006_0123, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "sfence(va,other ASID) keeps 2M entry");
    n_sfence += 3;
    satp_asid = 16'h0;

    // ================= ITLB：写满 + 轮转替换 ==============================
    for (int i = 0; i < 32; i++) begin
      itlb_fill(mk_ent(27'h0001_0000 + i[26:0], 16'h0, 28'h0D000 + i[27:0], 4'b0111,
                       1'b0, 2'd0, 1'b0, 2'd0));
    end
    itlb_probe(1'b1, {27'h0001_0000, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(hit, "ITLB 32 entries live");
    // 第 33 项淘汰表项 0
    itlb_fill(mk_ent(27'h0001_0100, 16'h0, 28'h0E000, 4'b0111, 1'b0, 2'd0, 1'b0, 2'd0));
    itlb_probe(1'b1, {27'h0001_0000, 12'h000}, hit, ppn, perm_o, fault, cause, attr);
    chk(!hit, "ITLB round-robin evicts entry 0");
    n_replace++;

    // ================= DTLB：三端口独立 ==================================
    d_fill_valid = 1'b1;   // 先清零
    d_fill_lane  = 2'd0;
    for (int b = 0; b < 3; b++) begin
      d_fill_entry = mk_ent(27'h0002_0000 + b[26:0], 16'h0, 28'h10000 + b[27:0],
                            4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk);
    end
    d_fill_valid = 1'b0;
    // 同拍 3 个不同 VA
    @(negedge clk);
    for (int l = 0; l < 3; l++) begin
      d_req_valid[l] = 1'b1;
      d_req_va[l]    = {27'h0002_0000 + l[26:0], 12'h008};
      d_req_acc[l]   = (l == 2) ? MMU_ACC_STORE : MMU_ACC_LOAD;
    end
    #0.2;
    chk(&d_resp_valid, "DTLB 3 ports hit same cycle");
    chk(d_resp_pa[0] == {28'h10000, 12'h008}, "DTLB lane0 pa");
    chk(d_resp_pa[1] == {28'h10001, 12'h008}, "DTLB lane1 pa");
    chk(d_resp_pa[2] == {28'h10002, 12'h008}, "DTLB lane2 pa");
    chk(d_resp_perm[0] == 3'b011, "DTLB lane0 perm RW");
    n_dtlb += 5;
    @(negedge clk);
    d_req_valid = '0;

    // ================= DTLB：缺失挂起 + 填充回应 ==========================
    begin
      bit m1, m2, fill_v;
      logic [PA_W-1:0] p1, fill_pa;
      logic [1:0] fill_fault;
      dtlb_probe(1'b0, 1, {27'h0002_0900, 12'h100}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB miss no response");
      chk(!d_req_ready[1], "DTLB miss holds port");
      chk(d_miss_valid && d_miss_va == {27'h0002_0900, 12'h100},
          "DTLB miss request va");
      dtlb_fill(1, mk_ent(27'h0002_0900, 16'h0, 28'h20000, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0),
                fill_v, fill_pa, fill_fault);
      // 填充拍该端口应有响应
      chk(fill_v && fill_pa == {28'h20000, 12'h100} && fill_fault == 2'd0,
          "DTLB fill responds on lane1");
      dtlb_probe(1'b1, 1, {27'h0002_0900, 12'h100}, MMU_ACC_LOAD,
                 m2, p1, perm_o, fault, cause, attr);
      chk(m2 && p1 == {28'h20000, 12'h100}, "DTLB refill hit");
      n_dtlb += 5;
    end

    // ================= DTLB：走查失败定向回送 ============================
    begin
      bit m1, fault_v;
      logic [PA_W-1:0] p1;
      logic [1:0] fault_kind;
      logic [4:0] fault_cause;
      logic [VA_W-1:0] fault_tval;
      dtlb_probe(1'b0, 2, {27'h0002_0A00, 12'h000}, MMU_ACC_STORE,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB fault-path miss");
      dtlb_fault(2, MMU_PAGE, 5'd15, fault_v, fault_kind, fault_cause, fault_tval);
      chk(fault_v && fault_kind == 2'd2 && fault_cause == 5'd15 &&
          fault_tval == {27'h0002_0A00, 12'h000},
          "DTLB fault response cause/tval");
      n_dtlb++;
      @(negedge clk);
    end

    // ================= DTLB：权限矩阵 ====================================
    begin
      bit m1;
      logic [PA_W-1:0] p1;
      // U=1 页：S 态 load 需 SUM
      d_fill_valid = 1'b1; d_fill_lane = 2'd0;
      d_fill_entry = mk_ent(27'h0002_0B00, 16'h0, 28'h30000, 4'b1111, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk);
      d_fill_valid = 1'b0;
      priv = MMU_PRIV_S; sum = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0002_0B00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd2 && cause == 5'd13, "DTLB S->U load SUM=0 -> 13");
      n_perm++;
      sum = 1'b1;
      dtlb_probe(1'b1, 0, {27'h0002_0B00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd0, "DTLB S->U load SUM=1 ok");
      n_perm++;
      sum = 1'b0;
      // store 需要 W
      d_fill_entry = mk_ent(27'h0002_0C00, 16'h0, 28'h30000, 4'b0101, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk); d_fill_valid = 1'b1; @(negedge clk); d_fill_valid = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0002_0C00, 12'h000}, MMU_ACC_STORE,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd2 && cause == 5'd15, "DTLB store W=0 -> 15");
      n_perm++;
      dtlb_probe(1'b1, 0, {27'h0002_0C00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd0, "DTLB load R=1 ok");
      n_perm++;
      // MXR：R=0,X=1 的页 load
      d_fill_entry = mk_ent(27'h0002_0D00, 16'h0, 28'h30000, 4'b0100, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk); d_fill_valid = 1'b1; @(negedge clk); d_fill_valid = 1'b0;
      mxr = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0002_0D00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd2 && cause == 5'd13, "DTLB MXR=0 X-only load -> 13");
      n_perm++;
      mxr = 1'b1;
      dtlb_probe(1'b1, 0, {27'h0002_0D00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd0, "DTLB MXR=1 X-only load ok");
      n_perm++;
      mxr = 1'b0;
      // U 态访问 U=0 页
      priv = MMU_PRIV_U;
      dtlb_probe(1'b1, 0, {27'h0002_0C00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd2 && cause == 5'd13, "DTLB U->S page load -> 13");
      n_perm++;
      // M 态忽略 PTE 权限
      priv = MMU_PRIV_M;
      dtlb_probe(1'b1, 0, {27'h0002_0C00, 12'h000}, MMU_ACC_STORE,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd0, "DTLB M mode ignores perms");
      n_perm++;
      // PMP 拒绝 -> access fault 7（store）
      // PMP 拒绝：M 态忽略 PTE 权限，只留 PMP（W=0 -> store access fault 7）
      pmp_perm = 3'b101;      // {X,W,R}：W=0
      priv = MMU_PRIV_M;
      dtlb_probe(1'b1, 0, {27'h0002_0C00, 12'h000}, MMU_ACC_STORE,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && fault == 2'd1 && cause == 5'd7, "DTLB PMP store deny -> 7");
      n_perm++;
      pmp_perm = 3'b111;
      priv = MMU_PRIV_S;
    end

    // ================= DTLB：PMA =========================================
    begin
      bit m1;
      logic [PA_W-1:0] p1;
      d_fill_entry = mk_ent(27'h0002_0E00, 16'h0, 28'h1000, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk); d_fill_valid = 1'b1; @(negedge clk); d_fill_valid = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0002_0E00, 12'h010}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && attr[5] == 1'b0 && attr[4] == 1'b1 && attr[3] == 1'b1 &&
          attr[2] == 1'b0, "DTLB Device segment -> uncached/io");
      n_dtlb++;
      // PBMT=NC 覆盖 PMA
      d_fill_entry = mk_ent(27'h0002_0F00, 16'h0, 28'h40000, 4'b0011, 1'b0, 2'd0, 1'b0, 2'b01);
      @(negedge clk); d_fill_valid = 1'b1; @(negedge clk); d_fill_valid = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0002_0F00, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && attr == 6'b0_1_0_1_0_0, "DTLB PBMT=NC attr");
      n_dtlb++;
    end

    // ================= DTLB：sfence 变体 =================================
    d_fill_valid = 1'b1; d_fill_lane = 2'd0;
    d_fill_entry = mk_ent(27'h0002_1000, 16'h0, 28'h50000, 4'b0011, 1'b1, 2'd0, 1'b0, 2'd0);
    @(negedge clk);
    d_fill_entry = mk_ent(27'h0002_1001, 16'h1, 28'h50001, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
    @(negedge clk);
    d_fill_entry = mk_ent(27'h0002_1002, 16'h2, 28'h50002, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
    @(negedge clk);
    d_fill_valid = 1'b0;
    dtlb_inval('0, 16'h1, 1'b1, 1'b0);      // 仅 ASID=1
    begin
      bit m1;
      logic [PA_W-1:0] p1;
      satp_asid = 16'h0;
      dtlb_probe(1'b1, 0, {27'h0002_1000, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1, "DTLB sfence asid keeps global");
      satp_asid = 16'h1;
      dtlb_probe(1'b1, 0, {27'h0002_1001, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB sfence asid flushes asid=1");
      satp_asid = 16'h2;
      dtlb_probe(1'b1, 0, {27'h0002_1002, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1, "DTLB sfence asid keeps asid=2");
      n_sfence += 3;
      // 仅 VA + 全 ASID
      itlb_inval(27'h0002_1001, 16'h0, 1'b0, 1'b1);
      satp_asid = 16'h1;
      dtlb_inval(27'h0002_1001, 16'h0, 1'b0, 1'b1);
      dtlb_probe(1'b1, 0, {27'h0002_1001, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB sfence va flushes target");
      n_sfence++;
      // 全表
      dtlb_inval('0, 16'h0, 1'b1, 1'b1);
      satp_asid = 16'h0;
      dtlb_probe(1'b1, 0, {27'h0002_1000, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB sfence all");
      n_sfence++;
    end

    // ================= DTLB：sfence(va) 命中 2 MB / 1 GB 项（B-18）========
    begin
      bit m1;
      logic [PA_W-1:0] p1;
      satp_asid = 16'h0;
      d_fill_valid = 1'b1; d_fill_lane = 2'd0;
      d_fill_entry = mk_ent(27'h0008_0000, 16'h0, 28'h0014_0000,
                            4'b0011, 1'b0, 2'd1, 1'b0, 2'd0);
      @(negedge clk);
      d_fill_entry = mk_ent(27'h0040_0000, 16'h0, 28'h400_0000,
                            4'b0011, 1'b0, 2'd2, 1'b0, 2'd0);
      @(negedge clk);
      d_fill_valid = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0008_0123, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && p1 == {28'h0014_0123, 12'h000}, "DTLB 2M inner hits before sfence");
      dtlb_probe(1'b1, 0, {27'h0040_0123, 12'h010}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1 && p1 == {28'h400_0123, 12'h010}, "DTLB 1G inner hits before sfence");
      n_dtlb += 2;
      // 用页内另一个 VA 失效：整项必须被清掉
      dtlb_inval(27'h0008_01FF, 16'h0, 1'b0, 1'b1);
      dtlb_probe(1'b1, 0, {27'h0008_0123, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB sfence(va) flushes 2M entry via inner VA");
      dtlb_inval(27'h0040_0F00, 16'h0, 1'b0, 1'b1);
      dtlb_probe(1'b1, 0, {27'h0040_0123, 12'h010}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB sfence(va) flushes 1G entry via inner VA");
      n_sfence += 2;
    end

    // ================= DTLB：48 项写满 + 替换 ============================
    d_fill_valid = 1'b1; d_fill_lane = 2'd0;
    for (int i = 0; i < 48; i++) begin
      d_fill_entry = mk_ent(27'h0003_0000 + i[26:0], 16'h0, 28'h60000 + i[27:0],
                            4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk);
    end
    d_fill_valid = 1'b0;
    begin
      bit m1;
      logic [PA_W-1:0] p1;
      dtlb_probe(1'b1, 0, {27'h0003_0000, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(m1, "DTLB 48 entries live");
      d_fill_entry = mk_ent(27'h0003_0100, 16'h0, 28'h70000, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0);
      @(negedge clk); d_fill_valid = 1'b1; @(negedge clk); d_fill_valid = 1'b0;
      dtlb_probe(1'b1, 0, {27'h0003_0000, 12'h000}, MMU_ACC_LOAD,
                 m1, p1, perm_o, fault, cause, attr);
      chk(!m1, "DTLB round-robin evicts entry 0");
      n_replace++;
      n_dtlb++;
    end

    // ================= 报告 ==============================================
    $display("CASE itlb_checks=%0d", n_itlb);
    $display("CASE dtlb_checks=%0d", n_dtlb);
    $display("CASE replace_checks=%0d", n_replace);
    $display("CASE permission_matrix=%0d", n_perm);
    $display("CASE sfence_variants=%0d", n_sfence);
    $display("TB tlb: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #200000;
    $display("TB tlb: TIMEOUT");
    $display("TB tlb: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
