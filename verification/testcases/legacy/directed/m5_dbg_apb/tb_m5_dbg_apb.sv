// =============================================================================
// 文件: verification/testcases/directed/m5_dbg_apb/tb_m5_dbg_apb.sv
// 模块: tb_m5_dbg_apb — cluster 级 APB 调试总线端到端判据（T5 / C-DBG-14/15/16）
//
// 拓扑：本 TB 只例化 `openpif_cluster`（`DBG_APB_EN=1`），用两个 APB master 模型
//   驱动 `i_tdt_dmi_*`（口 0 = tdt_dmi_top）与 `i_pad_tdt_dmi_*`（口 1 = SYSAPB），
//   访问 cluster 内**真实** `openpif_dm` 的寄存器 —— 判据全部落在 DM 的
//   `dmcontrol` / `dmstatus` 上，因此它验的是「APB → DMI → DM」整条链路。
//
// 判据：
//   A1 复位后：pready=0、nextdm = NEXTDM_BASE（含 4 KB 对齐）
//   A2 口 0 写 dmcontrol.dmactive=1 → DM 内部状态翻转：读 dmcontrol 得 bit0=1
//   A3 口 0 读 dmstatus（版本域非 0）→ 与 `openpif_dm_pkg::DMSTATUS_VERSION` 一致
//   A4 未对齐地址（paddr[1:0]!=0）→ pslverr=1 且 pready=1（不发起 DMI）
//   A5 SYSAPB 关闭（`i_pad_tdt_sysapb_en=0`）时口 1 访问 → pslverr=1；
//      打开后同一访问成功（口 1 独立可用）
//   A6 口 0 改写 dmcontrol.dmactive=0 → 读回 bit0=0（写通路双向）
//
// 说明：`DBG_APB_EN=1` 时 cluster 的顶层 `i_dmi_req_*` 不走 DM（见 cluster §4a），
//   本 TB 不接那条通路。
//
// @spec-ref: inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md
//            表 8.2/8.3/8.4、§8.1.1–8.1.3
// @spec-ref: plan/ongoing/wiring/TrackD.md §2
// =============================================================================

`timescale 1ns/1ps

module tb_m5_dbg_apb;

  import openpif_dm_pkg::*;

  // ---------------------------------------------------------------------------
  // 记账
  // ---------------------------------------------------------------------------
  int n_check = 0;
  int n_fail  = 0;

  task automatic check(input logic cond, input string msg);
    n_check = n_check + 1;
    if (cond !== 1'b1) begin
      n_fail = n_fail + 1;
      $display("[FAIL] %s", msg);
    end else begin
      $display("[ok]   %s", msg);
    end
  endtask

  // DMI 寄存器地址 → APB 字节地址（paddr = {dmi_addr, 2'b00}）
  function automatic logic [11:0] apb_addr(input logic [9:0] dmi_addr);
    apb_addr = {dmi_addr, 2'b00};
  endfunction

  // ---------------------------------------------------------------------------
  // 时钟 / 复位
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_b = 1'b0;
  always #5 clk = ~clk;

  // ---- APB master 模型（口 0 = tdt_dmi_top / 口 1 = SYSAPB）------------------
  logic        psel0, penable0, pwrite0;
  logic [11:0] paddr0;
  logic [31:0] pwdata0;
  logic        pready0, pslverr0;
  logic [31:0] prdata0;

  logic        sysapb_en;
  logic        psel1, penable1, pwrite1;
  logic [11:0] paddr1;
  logic [31:0] pwdata1;
  logic        pready1, pslverr1;
  logic [31:0] prdata1;

  // ---- 退役观测（本 TB 不启动核，只做 X/恒定值判据）------------------------
  logic [3:0][2:0]      pad_retire;
  logic [3:0][2:0][39:0] pad_retire_pc;
  logic [3:0][63:0]     pad_mstatus;
  logic [3:0]           pad_dbg_port;
  logic [3:0]           core_halted;
  logic [3:0][1:0]      core_lpmd_b, core_priv;

  // 设计选定的 nextdm 基址（1 KB 对齐，内部追加 2'b00 → 4 KB 对齐）
  localparam logic [31:0] NEXTDM_BASE = 32'h0000_1000;

  logic clk_i;
  assign clk_i = clk;

  openpif_cluster #(
    .N_HART       (4),
    .DBG_EN       (1'b1),
    .DBG_APB_EN   (1'b1),   // ← 本用例的开关
    .DFT_EN       (1'b0),
    .SBA_EN       (1'b0),
    .ICG_EN       (1'b0),
    .NEXTDM_BASE  (NEXTDM_BASE)
  ) dut (
    .i_pll_cpu_clk        (clk),
    .i_rst_b              (rst_b),
    .i_core_rst_b         (4'b1111),
    .o_dm_ndmreset_n      (),
    .o_dm_hartreset_n     (),
    .i_core_hartid        ('0),
    .o_core_halted        (core_halted),
    .o_core_lpmd_b        (core_lpmd_b),
    .o_core_priv          (core_priv),
    .i_pic_src            ('0),
    .i_pic_src_cfg        ('0),
    .i_sys_cnt            (64'd0),
    .i_core_clint_ee      ('0),
    .i_core_stce          ('0),
    .o_ciu_async_abort_int(),
    // 顶层 DMI 直连口：`DBG_APB_EN=1` 下不使用（cluster 内部恒 0 出口）
    .i_dmi_req_vld        (1'b0),
    .i_dmi_req_op         (2'b00),
    .i_dmi_req_addr       (10'd0),
    .i_dmi_req_data       (32'd0),
    .o_dmi_rsp_vld        (),
    .o_dmi_rsp_op         (),
    .o_dmi_rsp_data       (),
    // 存储口：本 TB 不启动核（复位保持），只给恒空闲
    .o_mem_req_valid      (),
    .o_mem_req_we         (),
    .o_mem_req_addr       (),
    .o_mem_req_wdata      (),
    .o_mem_req_wstrb      (),
    .i_mem_req_ready      (1'b1),
    .i_mem_rsp_valid      (1'b0),
    .i_mem_rsp_rdata      (64'd0),
    .o_retire_vld         (),
    .o_retire_pc          (),
    .o_retire_insn        (),
    .o_retire_len         (),
    .o_retire_rd          (),
    .o_retire_wdata       (),
    .o_retire_has_rd      (),
    .o_retire_priv        (),
    .o_coh_busy           (),
    .o_coh_inval_cnt      (),
    .o_coh_bcast_cnt      (),
    .o_coh_state          (),
    .i_cpu_l2cache_flush_req (1'b0),
    .o_cpu_l2cache_flush_done(),
    .o_cpu_no_op          (),
    .o_cpu_clk_gate_ok    (),
    .i_core_iso_en        ('0),
    .i_cluster_iso_en     (1'b0),
    .o_core_unavail       (),
    .o_iso_active         (),
    // ---- 本用例的被测面 ----
    .i_pad_yy_scan_enable     (1'b0),
    .i_pad_yy_scan_mode       (1'b0),
    .i_pad_yy_icg_scan_en     (1'b0),
    .i_pad_yy_scan_rst_b      (1'b0),
    .i_pad_yy_dft_clk_rst_b   (1'b0),
    .i_pad_yy_dft_clk_disable (1'b0),
    .i_pad_yy_dft_ram_hold    (1'b0),
    .i_pad_yy_dft_mcp_hold    (1'b0),
    .i_pad_yy_dft_clk_sel     (1'b0),
    .i_pad_yy_mbist_mode      (1'b0),
    .i_pad_yy_mbist_req       (1'b0),
    .i_pad_yy_mbist_rst_b     (1'b0),
    .i_pad_cpu_no_retire_threshold (64'd0),
    .o_core_pad_retire        (pad_retire),
    .o_core_pad_retire_pc     (pad_retire_pc),
    .o_core_pad_mstatus       (pad_mstatus),
    .o_core_pad_cpu_debug_port(pad_dbg_port),
    .i_tdt_dmi_psel       (psel0),
    .i_tdt_dmi_penable    (penable0),
    .i_tdt_dmi_pwrite     (pwrite0),
    .i_tdt_dmi_paddr      (paddr0),
    .i_tdt_dmi_pwdata     (pwdata0),
    .o_tdt_dmi_pready     (pready0),
    .o_tdt_dmi_pslverr    (pslverr0),
    .o_tdt_dmi_prdata     (prdata0),
    .i_pad_tdt_sysapb_en  (sysapb_en),
    .i_pad_tdt_dmi_psel   (psel1),
    .i_pad_tdt_dmi_penable(penable1),
    .i_pad_tdt_dmi_pwrite (pwrite1),
    .i_pad_tdt_dmi_paddr  (paddr1),
    .i_pad_tdt_dmi_pwdata (pwdata1),
    .o_tdt_dmi_pad_pready (pready1),
    .o_tdt_dmi_pad_pslverr(pslverr1),
    .o_tdt_dmi_pad_prdata (prdata1),
    .o_tdt_dm_nextdm      (),
    .o_sba_req_vld        (),
    .o_sba_req_wr         (),
    .o_sba_req_addr       (),
    .o_sba_req_wdata      (),
    .o_sba_req_size       (),
    .i_sba_rsp_vld        (1'b0),
    .i_sba_rsp_err        (1'b0),
    .i_sba_rsp_rdata      (32'd0)
  );

  // ---------------------------------------------------------------------------
  // APB 事务（标准 2 相：setup(psel=1,penable=0) → access(penable=1) → pready）
  //   port_sel1 = 1 → 口 1（SYSAPB），0 → 口 0
  // ---------------------------------------------------------------------------
  task automatic apb_xfer(input logic port_sel1, input logic wr,
                          input logic [11:0] addr, input logic [31:0] wdata,
                          output logic [31:0] rdata, output logic err);
    // 全部在 negedge 驱动/采样：DUT 是 posedge 触发器，避免与 NBA 竞争
    @(negedge clk);
    if (port_sel1) begin
      psel1 = 1'b1; penable1 = 1'b0; pwrite1 = wr; paddr1 = addr; pwdata1 = wdata;
    end else begin
      psel0 = 1'b1; penable0 = 1'b0; pwrite0 = wr; paddr0 = addr; pwdata0 = wdata;
    end
    // access phase
    @(negedge clk);
    if (port_sel1) begin
      rdata = 32'h0; err = 1'b0;
      if (psel1) penable1 = 1'b1;
    end else begin
      rdata = 32'h0; err = 1'b0;
      if (psel0) penable0 = 1'b1;
    end
    // 等 pready（DMI 往返：DM 固定 1 拍）；超时由外层 timeout 兜底
    while (!(port_sel1 ? pready1 : pready0)) @(negedge clk);
    #1;
    rdata = port_sel1 ? prdata1 : prdata0;
    err   = port_sel1 ? pslverr1 : pslverr0;
    @(negedge clk);
    if (port_sel1) begin
      psel1 = 1'b0; penable1 = 1'b0;
    end else begin
      psel0 = 1'b0; penable0 = 1'b0;
    end
    repeat (2) @(negedge clk);   // 回 IDLE
  endtask

  // ---------------------------------------------------------------------------
  // 主流程
  // ---------------------------------------------------------------------------
  logic [31:0] rd;
  logic        err;

  initial begin
    psel0 = 0; penable0 = 0; pwrite0 = 0; paddr0 = 0; pwdata0 = 0;
    psel1 = 0; penable1 = 0; pwrite1 = 0; paddr1 = 0; pwdata1 = 0;
    sysapb_en = 1'b0;

    // 复位
    repeat (4) @(posedge clk);
    rst_b = 1'b1;
    repeat (4) @(posedge clk);

    // ---- A1：复位后空闲 ----
    check(pready0 === 1'b0 && pready1 === 1'b0, "A1 pready low when idle");
    check(dut.o_tdt_dm_nextdm === {NEXTDM_BASE[31:2], 2'b00},
          $sformatf("A1 nextdm = 0x%08x", dut.o_tdt_dm_nextdm));
    check(dut.o_sba_req_vld === 1'b0, "A1 SBA idle (SBA_EN=0)");
    // 核未启动：观测口必须是确定值（Verilator 2 态只能验「非 X 语义」的恒 0）
    check(pad_retire === '0, "A1 pad_retire 全 0（核无退休）");
    check(pad_dbg_port === '0, "A1 cpu_debug_port 恒 0（阈值=0）");

    // ---- A2：写 dmcontrol.dmactive=1，读回 ----
    apb_xfer(1'b0, 1'b1, apb_addr(DM_ADDR_DMCONTROL), 32'h1, rd, err);
    check(err === 1'b0, "A2 write dmcontrol: no slverr");
    apb_xfer(1'b0, 1'b0, apb_addr(DM_ADDR_DMCONTROL), 32'd0, rd, err);
    check(err === 1'b0 && rd[0] === 1'b1,
          $sformatf("A2 readback dmcontrol.dmactive=1 (rd=0x%08x)", rd));

    // ---- A3：读 dmstatus，版本域符合 pkg ----
    apb_xfer(1'b0, 1'b0, apb_addr(DM_ADDR_DMSTATUS), 32'd0, rd, err);
    check(err === 1'b0 && rd[3:0] === DMSTATUS_VERSION,
          $sformatf("A3 dmstatus.version=%0d (rd=0x%08x)", DMSTATUS_VERSION, rd));

    // ---- A4：未对齐地址 → pslverr ----
    apb_xfer(1'b0, 1'b0, apb_addr(DM_ADDR_DMCONTROL) | 12'h2, 32'd0, rd, err);
    check(err === 1'b1, "A4 misaligned address sets pslverr");

    // ---- A5：SYSAPB 关闭 → 口 1 pslverr；打开 → 成功 ----
    apb_xfer(1'b1, 1'b0, apb_addr(DM_ADDR_DMSTATUS), 32'd0, rd, err);
    check(err === 1'b1, "A5 port1 denied when sysapb_en=0");
    sysapb_en = 1'b1;
    repeat (2) @(posedge clk);
    apb_xfer(1'b1, 1'b0, apb_addr(DM_ADDR_DMSTATUS), 32'd0, rd, err);
    check(err === 1'b0 && rd[3:0] === DMSTATUS_VERSION,
          $sformatf("A5 port1 works when sysapb_en=1 (rd=0x%08x)", rd));

    // ---- A6：dmactive 清 0 后读回 ----
    apb_xfer(1'b0, 1'b1, apb_addr(DM_ADDR_DMCONTROL), 32'h0, rd, err);
    apb_xfer(1'b0, 1'b0, apb_addr(DM_ADDR_DMCONTROL), 32'd0, rd, err);
    check(err === 1'b0 && rd[0] === 1'b0,
          $sformatf("A6 dmactive cleared (rd=0x%08x)", rd));

    if (n_fail == 0) begin
      $display("RESULT tb_m5_dbg_apb: PASS (%0d checks)", n_check);
    end else begin
      $display("RESULT tb_m5_dbg_apb: FAIL (%0d/%0d checks failed)", n_fail, n_check);
    end
    $finish;
  end

  initial begin
    #200000;
    $display("RESULT tb_m5_dbg_apb: FAIL (timeout)");
    $finish;
  end

endmodule : tb_m5_dbg_apb
