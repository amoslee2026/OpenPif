// =============================================================================
// 文件: verification/testcases/directed/m5_dft_cfg/tb_m5_dft.sv
// 模块: tb_m5_dft — DFT 模式控制（openpif_dft + openpif_sram_cs_hold）逐条判据 TB
//
// 判据（按 INT 表 4.11 / 表 10.1 原文逐条）：
//   G1 功能模式：复位直通、扫描链不使能、时钟使能、RAM 片选不保持
//   G2 扫描模式：core 复位 ← scan_rst_b（与功能复位完全解耦）、分频逻辑复位 ←
//      dft_clk_rst_b、复位同步器旁路、scan_chain_en = scan_mode & scan_enable
//   G3 时钟：dft_clk_disable 关 core ICG 与 L2 RAM 分频时钟；mcp_hold 只关 L2 RAM
//      分频时钟；dft_clk_sel 选原始/分频时钟
//   G4 RAM hold：ram_hold 拉高 ⇒ ram_cs_hold=1，且 cs_hold 门把 cen_n 保持为 1
//   G5 MBIST：mbist_active = mode & req；mode=1 时功能复位绑定为 0；
//      mbist_rst_b 直通；mbist 期间功能 RAM 片选保持
//   G6 能力开关（SCAN_RST_EN/RAM_HOLD_EN/MCP_HOLD_EN/CLK_SEL_EN/CLK_DISABLE_EN/
//      MBIST_FORCE_RST = 0）逐项把对应功能退化为「无 DFT」
//
// 注意：DFT pad 只在 scan_mode=1 下驱动非 0 值（与真机一致），否则
// `openpif_dft` 的功能模式护栏会报 $error。
//
// @spec-ref: inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md 表 4.11 / 10.1
// @spec-ref: spec/ip/params.md §4（DFT 端口与配置矩阵）
// =============================================================================

`timescale 1ns/1ps

module tb_m5_dft;

  import openpif_params_pkg::*;

  logic clk, l2_clk;
  always #5  clk    = ~clk;
  always #10 l2_clk = ~l2_clk;

  // ---- pads ----
  logic pad_scan_enable, pad_scan_mode, pad_icg_scan_en, pad_scan_rst_b;
  logic pad_dft_clk_rst_b, pad_dft_clk_disable, pad_dft_ram_hold, pad_dft_mcp_hold;
  logic pad_dft_clk_sel, pad_mbist_mode, pad_mbist_req, pad_mbist_rst_b;
  logic func_rst_n;

  // ---- DUT（全能力开）----
  logic full_core_rst_n, full_clkdiv_rst_n, full_bypass, full_scan_chain;
  logic full_icg_scan_en, full_core_clk_en, full_l2_clk, full_l2_clk_en;
  logic full_ram_cs_hold, full_mbist_active, full_mbist_rst_n;

  openpif_dft #(
    .SCAN_RST_EN(1'b1), .RAM_HOLD_EN(1'b1), .MCP_HOLD_EN(1'b1),
    .CLK_SEL_EN(1'b1), .CLK_DISABLE_EN(1'b1), .MBIST_FORCE_RST(1'b1),
    .L2_CLK_DIV_EN(1'b1)
  ) u_full (
    .pad_yy_scan_enable    (pad_scan_enable),
    .pad_yy_scan_mode      (pad_scan_mode),
    .pad_yy_icg_scan_en    (pad_icg_scan_en),
    .pad_yy_scan_rst_b     (pad_scan_rst_b),
    .pad_yy_dft_clk_rst_b  (pad_dft_clk_rst_b),
    .pad_yy_dft_clk_disable(pad_dft_clk_disable),
    .pad_yy_dft_ram_hold   (pad_dft_ram_hold),
    .pad_yy_dft_mcp_hold   (pad_dft_mcp_hold),
    .pad_yy_dft_clk_sel    (pad_dft_clk_sel),
    .pad_yy_mbist_mode     (pad_mbist_mode),
    .pad_yy_mbist_req      (pad_mbist_req),
    .pad_yy_mbist_rst_b    (pad_mbist_rst_b),
    .func_rst_n            (func_rst_n),
    .cpu_clk               (clk),
    .l2_div_clk            (l2_clk),
    .core_rst_n_o          (full_core_rst_n),
    .clkdiv_rst_n_o        (full_clkdiv_rst_n),
    .rst_sync_bypass_o     (full_bypass),
    .scan_chain_en_o       (full_scan_chain),
    .icg_scan_en_o         (full_icg_scan_en),
    .core_clk_en_o         (full_core_clk_en),
    .l2_ram_clk_o          (full_l2_clk),
    .l2_ram_clk_en_o       (full_l2_clk_en),
    .ram_cs_hold_o         (full_ram_cs_hold),
    .mbist_active_o        (full_mbist_active),
    .mbist_rst_n_o         (full_mbist_rst_n)
  );

  // ---- DUT3：只有 CLK_SEL_EN=0、但 L2_CLK_DIV_EN=1（能力关 + 存在分频时钟）----
  // 本实例只观测 `l2_ram_clk_o`（验证「能力关 → 选分频」），其余输出故意不接。
  /* verilator lint_off PINCONNECTEMPTY */
  logic min2_l2_clk;
  openpif_dft #(
    .SCAN_RST_EN(1'b0), .RAM_HOLD_EN(1'b0), .MCP_HOLD_EN(1'b0),
    .CLK_SEL_EN(1'b0), .CLK_DISABLE_EN(1'b0), .MBIST_FORCE_RST(1'b0),
    .L2_CLK_DIV_EN(1'b1)
  ) u_nosel (
    .pad_yy_scan_enable    (pad_scan_enable),
    .pad_yy_scan_mode      (pad_scan_mode),
    .pad_yy_icg_scan_en    (pad_icg_scan_en),
    .pad_yy_scan_rst_b     (pad_scan_rst_b),
    .pad_yy_dft_clk_rst_b  (pad_dft_clk_rst_b),
    .pad_yy_dft_clk_disable(pad_dft_clk_disable),
    .pad_yy_dft_ram_hold   (pad_dft_ram_hold),
    .pad_yy_dft_mcp_hold   (pad_dft_mcp_hold),
    .pad_yy_dft_clk_sel    (pad_dft_clk_sel),
    .pad_yy_mbist_mode     (pad_mbist_mode),
    .pad_yy_mbist_req      (pad_mbist_req),
    .pad_yy_mbist_rst_b    (pad_mbist_rst_b),
    .func_rst_n            (func_rst_n),
    .cpu_clk               (clk),
    .l2_div_clk            (l2_clk),
    .core_rst_n_o          (),
    .clkdiv_rst_n_o        (),
    .rst_sync_bypass_o     (),
    .scan_chain_en_o       (),
    .icg_scan_en_o         (),
    .core_clk_en_o         (),
    .l2_ram_clk_o          (min2_l2_clk),
    .l2_ram_clk_en_o       (),
    .ram_cs_hold_o         (),
    .mbist_active_o        (),
    .mbist_rst_n_o         ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- DUT（全部能力关：等价「无 DFT」的生产配置）----
  logic min_core_rst_n, min_clkdiv_rst_n, min_bypass, min_scan_chain;
  logic min_core_clk_en, min_l2_clk, min_l2_clk_en, min_ram_cs_hold;
  logic min_mbist_active, min_icg_scan_en, min_mbist_rst_n;

  openpif_dft #(
    .SCAN_RST_EN(1'b0), .RAM_HOLD_EN(1'b0), .MCP_HOLD_EN(1'b0),
    .CLK_SEL_EN(1'b0), .CLK_DISABLE_EN(1'b0), .MBIST_FORCE_RST(1'b0),
    .L2_CLK_DIV_EN(1'b0)
  ) u_min (
    .pad_yy_scan_enable    (pad_scan_enable),
    .pad_yy_scan_mode      (pad_scan_mode),
    .pad_yy_icg_scan_en    (pad_icg_scan_en),
    .pad_yy_scan_rst_b     (pad_scan_rst_b),
    .pad_yy_dft_clk_rst_b  (pad_dft_clk_rst_b),
    .pad_yy_dft_clk_disable(pad_dft_clk_disable),
    .pad_yy_dft_ram_hold   (pad_dft_ram_hold),
    .pad_yy_dft_mcp_hold   (pad_dft_mcp_hold),
    .pad_yy_dft_clk_sel    (pad_dft_clk_sel),
    .pad_yy_mbist_mode     (pad_mbist_mode),
    .pad_yy_mbist_req      (pad_mbist_req),
    .pad_yy_mbist_rst_b    (pad_mbist_rst_b),
    .func_rst_n            (func_rst_n),
    .cpu_clk               (clk),
    .l2_div_clk            (l2_clk),
    .core_rst_n_o          (min_core_rst_n),
    .clkdiv_rst_n_o        (min_clkdiv_rst_n),
    .rst_sync_bypass_o     (min_bypass),
    .scan_chain_en_o       (min_scan_chain),
    .icg_scan_en_o         (min_icg_scan_en),
    .core_clk_en_o         (min_core_clk_en),
    .l2_ram_clk_o          (min_l2_clk),
    .l2_ram_clk_en_o       (min_l2_clk_en),
    .ram_cs_hold_o         (min_ram_cs_hold),
    .mbist_active_o        (min_mbist_active),
    .mbist_rst_n_o         (min_mbist_rst_n)
  );

  // ---- RAM 片选保持门 ----
  logic gate_hold, gate_cen_i, gate_cen_o;
  openpif_sram_cs_hold u_gate (.cen_n_i(gate_cen_i), .hold_i(gate_hold), .cen_n_o(gate_cen_o));

  int errs;
  task automatic chk(input string name, input bit cond);
    begin
      if (cond) $display("[unit] check %-52s PASS", name);
      else begin
        $display("[unit] check %-52s FAIL", name);
        errs = errs + 1;
      end
    end
  endtask

  // 在两个时钟的稳定相位（边沿 +2ns）各采样 4 拍，要求两个时钟网始终相同。
  // 不在边沿同一时刻采样：同一时间步内连续赋值与时钟变量的求值顺序可能不同。
  task automatic chk_clk_eq(input string name, input logic a, input logic b);
    bit ok;
    begin
      ok = 1'b1;
      for (int k = 0; k < 4; k++) begin
        @(negedge clk); #2; if (a !== b) ok = 1'b0;
        @(posedge clk); #2; if (a !== b) ok = 1'b0;
      end
      chk(name, ok);
    end
  endtask

  initial begin
    errs = 0;
    clk = 1'b0; l2_clk = 1'b0;
    pad_scan_enable = 0; pad_scan_mode = 0; pad_icg_scan_en = 0; pad_scan_rst_b = 1;
    pad_dft_clk_rst_b = 1; pad_dft_clk_disable = 0; pad_dft_ram_hold = 0;
    pad_dft_mcp_hold = 0; pad_dft_clk_sel = 0; pad_mbist_mode = 0;
    pad_mbist_req = 0; pad_mbist_rst_b = 1;
    func_rst_n = 1;
    gate_cen_i = 0; gate_hold = 0;
    #12;

    // =====================================================================
    // G1 功能模式（全 pad = 0）
    // =====================================================================
    $display("[unit] ---- G1 功能模式 ----");
    func_rst_n = 1'b1; #1;
    chk("G1 core_rst_n = func_rst_n(1)",   full_core_rst_n == 1'b1);
    chk("G1 clkdiv_rst_n = func_rst_n(1)", full_clkdiv_rst_n == 1'b1);
    func_rst_n = 1'b0; #1;
    chk("G1 core_rst_n = func_rst_n(0)",   full_core_rst_n == 1'b0);
    chk("G1 clkdiv_rst_n = func_rst_n(0)", full_clkdiv_rst_n == 1'b0);
    chk("G1 复位同步器不旁路",             full_bypass == 1'b0);
    chk("G1 扫描链不使能",                 full_scan_chain == 1'b0);
    chk("G1 core ICG 使能",                full_core_clk_en == 1'b1);
    chk("G1 L2 RAM 时钟使能",              full_l2_clk_en == 1'b1);
    chk("G1 RAM 片选不保持",               full_ram_cs_hold == 1'b0);
    chk("G1 mbist 不活跃",                 full_mbist_active == 1'b0);
    pad_icg_scan_en = 1'b1; #1;
    chk("G1 icg_scan_en 直通",             full_icg_scan_en == 1'b1);
    pad_icg_scan_en = 1'b0; #1;
    func_rst_n = 1'b1;
    pad_dft_clk_sel = 1'b0; #1;
    chk_clk_eq("G1 l2_ram_clk = 分频时钟(sel=0)", full_l2_clk, l2_clk);

    // =====================================================================
    // G2 扫描模式
    // =====================================================================
    $display("[unit] ---- G2 扫描模式 ----");
    pad_scan_mode  = 1'b1;
    pad_scan_rst_b = 1'b0;
    func_rst_n     = 1'b1;      // 功能复位释放，scan reset 有效
    #1;
    chk("G2 core 复位 ← scan_rst_b(0)",    full_core_rst_n == 1'b0);
    chk("G2 复位同步器旁路",               full_bypass == 1'b1);
    pad_scan_rst_b = 1'b1;      // scan reset 释放，但功能复位仍有效
    func_rst_n     = 1'b0; #1;
    chk("G2 core 复位 ← scan_rst_b(1) 覆盖功能复位", full_core_rst_n == 1'b1);
    // 分频逻辑复位独立于 scan_rst_b
    pad_scan_rst_b    = 1'b0;
    pad_dft_clk_rst_b = 1'b1; #1;
    chk("G2 clkdiv 复位 ← dft_clk_rst_b(1)（不受 scan_rst_b 影响）",
        full_clkdiv_rst_n == 1'b1);
    pad_dft_clk_rst_b = 1'b0; #1;
    chk("G2 clkdiv 复位 ← dft_clk_rst_b(0)", full_clkdiv_rst_n == 1'b0);
    // 扫描链使能 = scan_mode & scan_enable
    pad_scan_enable = 1'b0; #1;
    chk("G2 scan_enable=0 → 扫描链不使能",  full_scan_chain == 1'b0);
    pad_scan_enable = 1'b1; #1;
    chk("G2 scan_enable=1 → 扫描链使能",    full_scan_chain == 1'b1);
    pad_scan_mode = 1'b0; #1;   // 退出扫描模式
    chk("G2 scan_mode=0 时 scan_enable 无效", full_scan_chain == 1'b0);
    pad_scan_mode = 1'b1; #1;

    // =====================================================================
    // G3 时钟（扫描模式下驱动，避免功能模式护栏报错）
    // =====================================================================
    $display("[unit] ---- G3 时钟 ----");
    pad_dft_clk_disable = 1'b1; #1;
    chk("G3 clk_disable → core ICG 关",     full_core_clk_en == 1'b0);
    chk("G3 clk_disable → L2 RAM 分频关",   full_l2_clk_en == 1'b0);
    pad_dft_clk_disable = 1'b0;
    pad_dft_mcp_hold    = 1'b1; #1;
    chk("G3 mcp_hold → L2 RAM 分频关",      full_l2_clk_en == 1'b0);
    chk("G3 mcp_hold 不影响 core ICG",      full_core_clk_en == 1'b1);
    pad_dft_mcp_hold = 1'b0; #1;
    chk("G3 mcp_hold 释放后恢复",           full_l2_clk_en == 1'b1);
    pad_dft_clk_sel = 1'b1; #1;
    chk_clk_eq("G3 l2_ram_clk = 原始时钟(sel=1)", full_l2_clk, clk);
    pad_dft_clk_sel = 1'b0; #1;
    chk_clk_eq("G3 l2_ram_clk = 分频时钟(sel=0)", full_l2_clk, l2_clk);

    // =====================================================================
    // G4 RAM hold（scan shift）
    // =====================================================================
    $display("[unit] ---- G4 RAM hold ----");
    pad_dft_ram_hold = 1'b1; #1;
    chk("G4 ram_hold → ram_cs_hold=1",      full_ram_cs_hold == 1'b1);
    gate_hold = 1'b1; gate_cen_i = 1'b0; #1;
    chk("G4 cs_hold: cen_n(0) & hold → 1",  gate_cen_o == 1'b1);
    gate_cen_i = 1'b1; #1;
    chk("G4 cs_hold: cen_n(1) & hold → 1",  gate_cen_o == 1'b1);
    gate_hold = 1'b0; gate_cen_i = 1'b0; #1;
    chk("G4 cs_hold: 无 hold 时透传 0",      gate_cen_o == 1'b0);
    pad_dft_ram_hold = 1'b0; #1;
    chk("G4 ram_hold 释放 → 不保持",         full_ram_cs_hold == 1'b0);

    // =====================================================================
    // G5 MBIST
    // =====================================================================
    $display("[unit] ---- G5 MBIST ----");
    pad_scan_mode  = 1'b0;
    pad_scan_enable = 1'b0;
    pad_mbist_mode = 1'b1;
    pad_mbist_req  = 1'b1;
    func_rst_n     = 1'b1; #1;
    chk("G5 mode&req → mbist_active=1",     full_mbist_active == 1'b1);
    chk("G5 mbist → 功能复位绑定为 0",       full_core_rst_n == 1'b0);
    chk("G5 mbist → 功能 RAM 片选保持",      full_ram_cs_hold == 1'b1);
    pad_mbist_req = 1'b0; #1;
    chk("G5 req 撤销 → mbist_active=0",     full_mbist_active == 1'b0);
    chk("G5 mode 仍在 → 复位仍绑定 0",       full_core_rst_n == 1'b0);
    pad_mbist_mode = 1'b0; #1;
    chk("G5 退出 mbist → 复位回功能复位",    full_core_rst_n == 1'b1);
    chk("G5 退出 mbist → 片选不保持",        full_ram_cs_hold == 1'b0);
    pad_mbist_rst_b = 1'b0; #1;
    chk("G5 mbist_rst_b 直通(0)",           full_mbist_rst_n == 1'b0);
    pad_mbist_rst_b = 1'b1; #1;
    chk("G5 mbist_rst_b 直通(1)",           full_mbist_rst_n == 1'b1);

    // =====================================================================
    // G6 能力开关全关（u_min = 无 DFT 的生产配置）
    // =====================================================================
    $display("[unit] ---- G6 能力开关全关 ----");
    pad_scan_mode  = 1'b1;
    pad_scan_rst_b = 1'b0;
    func_rst_n     = 1'b1; #1;
    chk("G6 SCAN_RST_EN=0: 复位仍取功能复位", min_core_rst_n == 1'b1);
    chk("G6 SCAN_RST_EN=0: 不旁路同步器",     min_bypass == 1'b0);
    pad_scan_enable = 1'b1; #1;
    chk("G6 SCAN_RST_EN=0: 扫描链不使能",     min_scan_chain == 1'b0);
    pad_dft_ram_hold = 1'b1; #1;
    chk("G6 RAM_HOLD_EN=0: 片选不保持",       min_ram_cs_hold == 1'b0);
    pad_dft_mcp_hold = 1'b1; #1;
    chk("G6 MCP_HOLD_EN=0: 分频时钟照常",     min_l2_clk_en == 1'b1);
    pad_dft_clk_disable = 1'b1; #1;
    chk("G6 CLK_DISABLE_EN=0: core 时钟照常", min_core_clk_en == 1'b1);
    chk("G6 CLK_DISABLE_EN=0: L2 时钟照常",   min_l2_clk_en == 1'b1);
    pad_dft_clk_sel = 1'b0; #1;
    chk_clk_eq("G6 L2_CLK_DIV_EN=0: 恒选原始时钟", min_l2_clk, clk);
    // CLK_SEL_EN=0 但**存在**分频时钟 → 恒选分频时钟（功能默认，不是原始时钟）
    chk_clk_eq("G6 CLK_SEL_EN=0 且有分频: 选分频时钟", min2_l2_clk, l2_clk);
    chk("G6 SCAN_RST_EN=0: clkdiv 仍取功能复位", min_clkdiv_rst_n == 1'b1);
    pad_scan_mode = 1'b0;
    pad_mbist_mode = 1'b1;
    pad_mbist_req  = 1'b1; #1;
    chk("G6 MBIST_FORCE_RST=0: 复位不绑定 0", min_core_rst_n == 1'b1);
    chk("G6 MBIST_FORCE_RST=0: 仍报 mbist_active", min_mbist_active == 1'b1);
    pad_mbist_rst_b = 1'b0; #1;
    chk("G6 mbist_rst_b 直通(min 实例)",     min_mbist_rst_n == 1'b0);
    chk("G6 icg_scan_en 直通(min 实例)",     min_icg_scan_en == 1'b0);

    if (errs == 0) $display("RESULT m5_dft PASS");
    else           $display("RESULT m5_dft FAIL (%0d errors)", errs);
    $finish;
  end

endmodule : tb_m5_dft
