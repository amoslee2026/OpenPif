// =============================================================================
// tb_soc_debug — SoC 顶层 JTAG → DTM → DMI → DM → hart0 hook 端到端用例
//
// 拓扑
//   DUT   openpif_soc（N_CORES=1，DEBUG_EN=1，DBG_HARTS=1）
//         JTAG 5 线从 **pad** 驱动（不是直接捅 cluster），因此本用例同时覆盖
//         SoC 顶层 pad 引出 + cluster 内 openpif_dbg_top 的接线。
//   RAM   cluster_axi_ram #(PORTS=1)：程序区 0x8000_0000（自环 `jal x0,0`），
//         PB 访存落在非缓存低区 0x2000；TB 用 dbg_pa/dbg_data 回读口验证落盘。
//
// 判据（逐条打印 ok/FAIL，末行 `RESULT tb_soc_debug PASS|FAIL`）
//   T1 DTMCS/IDCODE 经 pad 可读（TAP → DTM 通路；DMI 10 bit 地址）
//   T2 dmactive=1 后 dmstatus.version=2（DM 活着）
//   T3 haltreq → dmstatus.allhalted=1、haltsum0[0]=1（halt hook 真到了 hart）
//   T4 抽象读 dcsr：xdebugver=4、cause=3（haltreq）；读 dpc = 复位向量 0x8000_0000
//      （论证：dpc 来自**真核**的 dcsr/dpc 通路，不是 DM 本地影子寄存器）
//   T5 抽象写 GPR a0=0xCAFEBABE、a1=0x2000，PB 执行 `sw a0,0(a1)` + `ebreak`：
//      cmderr=0 且 **RAM 里真的出现 0xCAFEBABE**（抽象命令 → PB → 核 LSU → AXI → RAM）
//   T6 dmcontrol.hartreset=1 → `tdt_dm_pad_hartreset_n[0]`=0 且 `core_rst_n_o[0]`=0；
//      清 0 后按 2 级同步链释放
//   T7 dmcontrol.ndmreset=1 → `tdt_dm_pad_ndmreset_n`=0 且核保持复位；DM 自身不被复位
//      （清 0 后 dmstatus 仍可读、hart 重新跑起来）
//   T8 resume：haltreq 清 + resumereq → anyresumeack=1、anyhalted=0，instret 继续增长
//      （本 DM 的 dmstatus[11:10] any/allrunning 恒 0 —— 0.13.2 子集不建模 running 状态）
//   T9 dmactive=0 → haltsum0=0（DM 关闭后不再报告 halt）
//
// 时钟：core clk 10 ns（100 MHz），JTAG tclk 40 ns（25 MHz，1:4 异步）。
//
// @spec-ref spec/design/mas_debug.md §2/§4/§5/§8
// @spec-ref inputs_docs/integration_manual_r2s1 §13.1/§13.3
// =============================================================================
`timescale 1ns/1ps

module tb_soc_debug;
  import openpif_params_pkg::*;
  import openpif_dm_pkg::*;

  // ---- 地址图 ---------------------------------------------------------------
  localparam logic [63:0] BOOT_PC  = 64'h0000_0000_8000_0000;  // rvba strap
  localparam logic [39:0] PB_PA    = 40'h00_0000_2000;         // PB 访存目标（NC 低区）
  localparam logic [31:0] PB_WDATA = 32'hCAFE_BABE;

  // ---- 时钟 / 复位 / JTAG ---------------------------------------------------
  localparam int unsigned CLK_HALF  = 5;
  localparam int unsigned TCLK_HALF = 20;

  logic clk   = 1'b0;
  logic tclk  = 1'b0;
  logic trst_n = 1'b0;
  logic tms    = 1'b0;
  logic tdi    = 1'b0;
  wire  tdo;

  always #(CLK_HALF)  clk  = ~clk;
  always #(TCLK_HALF) tclk = ~tclk;

  logic pad_cpu_rst_b = 1'b0;
  logic [0:0] pad_core_rst_b = '0;

  // ---- DUT 侧信号 -----------------------------------------------------------
  logic [39:0] pad_core_rvba;
  logic [7:0]  pad_core_hartid;
  logic [63:0] sys_cnt_q;

  logic [0:0][7:0]  core_hartid;
  logic [0:0]       core_rst_n;
  logic [0:0][5:0]  core_ret_valid;
  logic [0:0][5:0][38:0] core_ret_pc;
  logic [0:0][5:0][31:0] core_ret_inst;
  logic [0:0]       core_halted;
  logic [0:0][63:0] core_instret;
  logic [0:0][63:0] core_mcause;
  logic [0:0][1:0]  core_lpmd_b;
  logic             cpu_no_op, cpu_flush_done;
  logic [0:0][3:0]  core_zoneid;
  logic [0:0][4:0]  core_par_violation;

  logic pad_tdt_dtm_tdo_en;      // TDO 本身见 `wire tdo;`（JTAG BFM 的采样点）
  logic tdt_dm_pad_ndmreset_n;
  logic [0:0] tdt_dm_pad_hartreset_n;

  // 系统 AXI 主口
  // 本用例不测中断：把 PLIC 源数压到 32，避免 SoC 顶层在 Verilator 里把
  // 1024 源的门级展开撑爆（与功能无关，只是仿真规模）。
  localparam int unsigned N_SRC = 32;
  logic [3:0]  m_arid, m_rid, m_awid, m_bid;
  logic [39:0] m_araddr, m_awaddr;
  logic [7:0]  m_arlen, m_awlen;
  logic [2:0]  m_arsize, m_awsize;
  logic [1:0]  m_arburst, m_awburst, m_ardomain, m_awdomain;
  logic [3:0]  m_arcache, m_arsnoop, m_awcache, m_awsnoop, m_rresp;
  logic [2:0]  m_arprot, m_awprot, m_awbar;
  logic        m_arlock, m_awlock, m_arvalid, m_arready, m_awvalid, m_awready;
  logic [127:0] m_rdata, m_wdata;
  logic [15:0]  m_wstrb;
  logic         m_rlast, m_rvalid, m_rready, m_wlast, m_wvalid, m_wready;
  logic [1:0]   m_bresp, ram_rresp;
  logic         m_bvalid, m_bready;
  assign m_rresp = {2'b00, ram_rresp};

  logic [N_SRC-1:0] irq_src, irq_src_pulse;

  always_ff @(posedge clk or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) sys_cnt_q <= 64'd0;
    else                sys_cnt_q <= sys_cnt_q + 64'd1;
  end

  assign irq_src       = '0;
  assign irq_src_pulse = '0;
  assign pad_core_rvba  = BOOT_PC[39:0];
  assign pad_core_hartid = 8'd0;

  // ---- RAM 回读口 -----------------------------------------------------------
  logic [39:0] dbg_pa0, dbg_pa1;
  logic [63:0] dbg_data0, dbg_data1;

  // ===========================================================================
  // DUT
  // ===========================================================================
  openpif_soc #(
      .N_CORES   (1),
      .HART_BASE (0),
      .N_SRC     (N_SRC),
      .DEBUG_EN  (1'b1),
      .DBG_HARTS (1)
  ) dut (
      .pll_cpu_clk     (clk),
      .pad_cpu_rst_b   (pad_cpu_rst_b),
      .pad_core_rst_b  (pad_core_rst_b),
      .pad_core_rvba   (pad_core_rvba),
      .pad_core_hartid (pad_core_hartid),
      .pad_cpu_sys_cnt (sys_cnt_q),

      .pad_yy_scan_enable     (1'b0),
      .pad_yy_scan_mode       (1'b0),
      .pad_yy_icg_scan_en     (1'b0),
      .pad_yy_scan_rst_b      (1'b0),
      .pad_yy_dft_clk_rst_b   (1'b0),
      .pad_yy_dft_clk_disable (1'b0),
      .pad_yy_dft_ram_hold    (1'b0),
      .pad_yy_dft_mcp_hold    (1'b0),
      .pad_yy_dft_clk_sel     (1'b0),
      .pad_yy_mbist_mode      (1'b0),
      .pad_yy_mbist_req       (1'b0),
      .pad_yy_mbist_rst_b     (1'b0),
      .pad_tdt_icg_scan_en    (1'b0),
      .pad_cpu_l2cache_init_disable (1'b0),

      .pad_tdt_dtm_tclk   (tclk),
      .pad_tdt_dtm_trst_b (trst_n),
      .pad_tdt_dtm_tms    (tms),
      .pad_tdt_dtm_tdi    (tdi),
      .pad_tdt_dtm_tdo    (tdo),
      .pad_tdt_dtm_tdo_en (pad_tdt_dtm_tdo_en),
      .tdt_dm_pad_ndmreset_n   (tdt_dm_pad_ndmreset_n),
      .tdt_dm_pad_hartreset_n  (tdt_dm_pad_hartreset_n),

      .core_pad_lpmd_b            (core_lpmd_b),
      .cpu_pad_no_op              (cpu_no_op),
      .pad_cpu_l2cache_flush_req  (1'b0),
      .cpu_pad_l2cache_flush_done (cpu_flush_done),
      .pad_core_iso_en            (1'b0),
      .pad_cpu_mdbgen             (1'b1),
      .pad_cpu_zdbgen             (16'hFFFF),
      .core_pad_zoneid            (core_zoneid),
      .core_pad_par_violation     (core_par_violation),

      .irq_src_i       (irq_src),
      .irq_src_pulse_i (irq_src_pulse),

      .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
      .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
      .m_arcache (m_arcache), .m_arprot (m_arprot), .m_ardomain (m_ardomain),
      .m_arsnoop (m_arsnoop), .m_arvalid (m_arvalid), .m_arready (m_arready),
      .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp),
      .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (m_rready),

      .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
      .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
      .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
      .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
      .m_awvalid (m_awvalid), .m_awready (m_awready),
      .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
      .m_wvalid (m_wvalid), .m_wready (m_wready),
      .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid),
      .m_bready (m_bready),

      .core_hartid_o         (core_hartid),
      .core_rst_n_o          (core_rst_n),
      .core_pad_retire_valid (core_ret_valid),
      .core_pad_retire_pc    (core_ret_pc),
      .core_pad_retire_inst  (core_ret_inst),
      .core_pad_halted       (core_halted),
      .core_instret_o        (core_instret),
      .core_mcause_o         (core_mcause)
  );

  // ===========================================================================
  // 平台 RAM（单口；PB 访存落 0x2000 低区，TB 用回读口验证）
  // ===========================================================================
  logic [0:0] toh_hit;
  logic [0:0][63:0] toh_data;

  cluster_axi_ram #(
      .PORTS      (1),
      .DRAM_BYTES (16 * 1024 * 1024),
      .LOW_BYTES  (64 * 1024),
      .LAT        (1)
  ) u_ram (
      .clk_i (clk), .rst_n (pad_cpu_rst_b),
      .s_arid ({m_arid}), .s_araddr ({m_araddr}), .s_arlen ({m_arlen}),
      .s_arsize ({m_arsize}), .s_arburst ({m_arburst}),
      .s_arvalid ({m_arvalid}), .s_arready ({m_arready}),
      .s_rid ({m_rid}), .s_rdata ({m_rdata}), .s_rresp (ram_rresp),
      .s_rlast ({m_rlast}), .s_rvalid ({m_rvalid}), .s_rready ({m_rready}),
      .s_awid ({m_awid}), .s_awaddr ({m_awaddr}), .s_awlen ({m_awlen}),
      .s_awsize ({m_awsize}), .s_awburst ({m_awburst}),
      .s_awvalid ({m_awvalid}), .s_awready ({m_awready}),
      .s_wdata ({m_wdata}), .s_wstrb ({m_wstrb}), .s_wlast ({m_wlast}),
      .s_wvalid ({m_wvalid}), .s_wready ({m_wready}),
      .s_bid ({m_bid}), .s_bresp ({m_bresp}), .s_bvalid ({m_bvalid}),
      .s_bready ({m_bready}),
      .tohost_hit_o (toh_hit), .tohost_data_o (toh_data),
      .dbg_pa0 (dbg_pa0), .dbg_pa1 (dbg_pa1),
      .dbg_data0 (dbg_data0), .dbg_data1 (dbg_data1)
  );

  // ===========================================================================
  // 判据累加器
  // ===========================================================================
  int checks = 0;
  int errors = 0;

  task automatic check(input string name, input bit cond);
    checks++;
    if (cond) $display("  ok   %s", name);
    else begin
      errors++;
      $display("  FAIL %s", name);
    end
  endtask

  // ===========================================================================
  // JTAG BFM（与厂商 JTAG_DRV.vh / tb_openpif_debug 同拍序）
  //   tclk 下降沿驱动 TMS/TDI，上升沿采样 TDO。
  // ===========================================================================
  task automatic tap_step(input logic t_v, input logic d_v, output logic q);
    @(negedge tclk);
    tms = t_v;
    tdi = d_v;
    @(posedge tclk);
    q = tdo;
  endtask

  task automatic jtag_write_ir(input logic [4:0] ir);
    logic q;
    tap_step(1'b1, 1'b0, q);
    tap_step(1'b1, 1'b0, q);
    tap_step(1'b0, 1'b0, q);
    tap_step(1'b0, 1'b0, q);
    for (int i = 0; i < 5; i++) tap_step((i == 4), ir[i], q);
    tap_step(1'b1, 1'b0, q);
  endtask

  task automatic jtag_shift_dr(input int len, input logic [63:0] din,
                               output logic [63:0] dout);
    logic q;
    logic [63:0] rv;
    rv = '0;
    tap_step(1'b1, 1'b0, q);
    tap_step(1'b0, 1'b0, q);
    tap_step(1'b0, 1'b0, q);
    for (int i = 0; i < len; i++) begin
      tap_step((i == len - 1), din[i], q);
      rv[i] = q;
    end
    tap_step(1'b1, 1'b0, q);
    tap_step(1'b0, 1'b0, q);
    dout = rv;
  endtask

  task automatic dmi_scan(input logic [1:0] op, input logic [9:0] addr,
                          input logic [31:0] wdata,
                          output logic [31:0] rdata, output logic [1:0] rop);
    logic [63:0] dout;
    jtag_write_ir(IR_DMI);
    jtag_shift_dr(44, {addr, wdata, op}, dout);
    rop   = dout[1:0];
    rdata = dout[33:2];
  endtask

  task automatic jtag_trst_pulse();
    trst_n = 1'b0;
    tms    = 1'b0;
    tdi    = 1'b0;
    repeat (4) @(negedge tclk);
    trst_n = 1'b1;
    repeat (3) @(negedge tclk);
  endtask

  task automatic dmi_cmd(input logic [1:0] op, input logic [9:0] addr,
                         input logic [31:0] wdata, output logic [31:0] rdata);
    logic [31:0] rd;
    logic [1:0]  rop;
    dmi_scan(op, addr, wdata, rd, rop);
    for (int i = 0; i < 32; i++) begin
      dmi_scan(DMI_OP_NOP, addr, 32'd0, rd, rop);
      if (rop != DMI_OP_BUSY) break;
    end
    if (rop == DMI_OP_BUSY) begin
      errors++;
      $display("  FAIL dmi poll timeout addr=%h", addr);
    end
    rdata = rd;
  endtask

  task automatic dmi_write(input logic [9:0] addr, input logic [31:0] wdata);
    logic [31:0] d;
    dmi_cmd(DMI_OP_WRITE, addr, wdata, d);
  endtask

  task automatic dmi_read(input logic [9:0] addr, output logic [31:0] rdata);
    dmi_cmd(DMI_OP_READ, addr, 32'd0, rdata);
  endtask

  task automatic write_data(input int which, input logic [31:0] v);
    dmi_write(10'(DM_DATA0 + 8'(which)), v);
  endtask

  task automatic read_data(input int which, output logic [31:0] v);
    dmi_read(10'(DM_DATA0 + 8'(which)), v);
  endtask

  task automatic abscmd(input logic [2:0] size, input logic postinc,
                        input logic postexec, input logic transfer,
                        input logic wr, input logic [15:0] regno);
    logic [31:0] cmd, acs;
    cmd        = 32'd0;
    cmd[22:20] = size;
    cmd[19]    = postinc;
    cmd[18]    = postexec;
    cmd[17]    = transfer;
    cmd[16]    = wr;
    cmd[15:0]  = regno;
    dmi_write(10'(DM_COMMAND), cmd);
    for (int i = 0; i < 64; i++) begin
      dmi_read(10'(DM_ABSTRACTCS), acs);
      if (acs[12] == 1'b0) break;
    end
    if (acs[12] == 1'b1) begin
      errors++;
      $display("  FAIL abstract command busy timeout regno=%h", regno);
    end
  endtask

  task automatic read_cmderr(output logic [2:0] e);
    logic [31:0] acs;
    dmi_read(10'(DM_ABSTRACTCS), acs);
    e = acs[10:8];
  endtask

  task automatic clear_cmderr();
    logic [31:0] acs;
    dmi_read(10'(DM_ABSTRACTCS), acs);
    dmi_write(10'(DM_ABSTRACTCS), acs | 32'h0000_0700);
  endtask

  task automatic write_gpr(input logic [4:0] idx, input logic [63:0] v);
    write_data(0, v[31:0]);
    write_data(1, v[63:32]);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, 16'(16'h1000 + idx));
  endtask

  task automatic read_gpr(input logic [4:0] idx, output logic [63:0] v);
    logic [31:0] lo, hi;
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'(16'h1000 + idx));
    read_data(0, lo);
    read_data(1, hi);
    v = {hi, lo};
  endtask

  task automatic read_csr(input logic [11:0] a, output logic [63:0] v);
    logic [31:0] lo, hi;
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, {4'd0, a});
    read_data(0, lo);
    read_data(1, hi);
    v = {hi, lo};
  endtask

  task automatic poll_halted(input string tag, output bit ok);
    logic [31:0] v;
    ok = 1'b0;
    for (int i = 0; i < 64; i++) begin
      dmi_read(10'(DM_DMSTATUS), v);
      if (v[9] == 1'b1) begin ok = 1'b1; break; end
      repeat (8) @(posedge clk);
    end
    if (!ok) $display("  (poll_halted timeout: %s)", tag);
  endtask

  // ===========================================================================
  // 主流程
  // ===========================================================================
  logic [63:0] dout64;
  logic [31:0] rd32;
  logic [2:0]  cerr;
  logic [63:0] gv;
  logic [63:0] instret0, instret1;
  bit          hok;

  initial begin
    // ---- 复位序列：core 域先复位，JTAG trst 后把 TAP 带到 Run-Test/Idle ----
    pad_cpu_rst_b  = 1'b0;
    pad_core_rst_b = '0;
    trst_n         = 1'b0;
    tms            = 1'b0;
    tdi            = 1'b0;
    repeat (16) @(posedge clk);
    pad_cpu_rst_b  <= 1'b1;
    pad_core_rst_b <= '1;
    repeat (4) @(negedge tclk);
    trst_n = 1'b1;
    repeat (3) @(negedge tclk);      // TLR -> Run-Test/Idle
    repeat (20) @(posedge clk);
    $display("== tb_soc_debug start ==");

    // ---- T0 pad 层：TDO 输出使能 = DEBUG_EN ------------------------------
    check("T0 pad_tdt_dtm_tdo_en=1", pad_tdt_dtm_tdo_en === 1'b1);
    check("T0 复位后 ndmreset_n=1",  tdt_dm_pad_ndmreset_n === 1'b1);
    check("T0 复位后 hartreset_n=1", tdt_dm_pad_hartreset_n === 1'b1);

    // ---- T1 DTMCS / IDCODE（经 pad → cluster DTM）------------------------
    jtag_write_ir(IR_DTMCS);
    jtag_shift_dr(32, 32'd0, dout64);
    check("T1 dtmcs.version=1", dout64[3:0] == 4'd1);
    check("T1 dtmcs.abits=10",  dout64[9:4] == 6'd10);
    jtag_write_ir(IR_IDCODE);
    jtag_shift_dr(32, 32'd0, dout64);
    check("T1 idcode=0x1C9206DB", dout64[31:0] == 32'h1C92_06DB);

    // ---- T2 dmactive ------------------------------------------------------
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T2 上电 dmstatus.version=2", rd32[3:0] == 4'd2);
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);
    dmi_read(10'(DM_DMCONTROL), rd32);
    check("T2 dmactive=1", rd32[0] === 1'b1);

    // ---- T3 halt（hook 真的到 hart）--------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h8000_0001);
    poll_halted("haltreq", hok);
    check("T3 dmstatus.allhalted=1", hok);
    dmi_read(10'(DM_HALTSUM0), rd32);
    check("T3 haltsum0[0]=1", rd32[0] === 1'b1);
    dmi_read(10'(DM_DMCONTROL), rd32);
    check("T3 haltreq 自清（hart 已响应）", rd32[31] === 1'b0);

    // ---- T4 抽象读 dcsr / dpc（真核 CSR 通路）-----------------------------
    read_csr(12'h7b0, gv);
    check("T4 dcsr.xdebugver=4", gv[31:28] == 4'd4);
    check("T4 dcsr.cause=3(haltreq)", gv[8:6] == 3'd3);
    read_csr(12'h7b1, gv);
    $display("     dpc=0x%0h", gv);
    check("T4 dpc=复位向量(自环 PC)", gv == BOOT_PC);
    read_cmderr(cerr);
    check("T4 cmderr=0", cerr == 3'd0);

    // ---- T5 抽象命令 → PB 访存（st 真的落到 RAM）--------------------------
    dmi_write(10'(DM_PROGBUF0), 32'h00A5_A023);   // sw a0, 0(a1)
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);   // ebreak
    write_gpr(5'd10, {32'd0, PB_WDATA});          // a0 = 0xCAFEBABE
    read_cmderr(cerr);
    check("T5 写 a0 cmderr=0", cerr == 3'd0);
    // 写 a1 = 0x2000 并 postexec：同一条命令里触发 progbuf0/1（= 厂商 BFM 口径）
    write_data(0, PB_PA[31:0]);
    write_data(1, 32'd0);
    abscmd(3'd2, 1'b0, 1'b1, 1'b1, 1'b1, 16'h100B);
    read_cmderr(cerr);
    check("T5 PB store cmderr=0", cerr == 3'd0);
    dbg_pa0 = PB_PA;
    #1;
    $display("     RAM[0x%0h]=0x%08x", PB_PA, dbg_data0[31:0]);
    check("T5 RAM 内容=0xCAFEBABE", dbg_data0[31:0] === PB_WDATA);
    // 抽象 GPR 读回 a0 / a1（验证 GPR 读写两侧的对称性）
    read_gpr(5'd10, gv);
    check("T5 读回 a0", gv[31:0] === PB_WDATA);
    read_gpr(5'd11, gv);
    check("T5 读回 a1=0x2000", gv === {24'd0, PB_PA});

    // ---- T6 dmcontrol.hartreset ------------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h2000_0001);   // hartreset=1
    repeat (4) @(posedge clk);
    check("T6 pad hartreset_n[0]=0", tdt_dm_pad_hartreset_n[0] === 1'b0);
    check("T6 核被按在复位", core_rst_n[0] === 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);   // 清 hartreset
    repeat (4) @(posedge clk);
    check("T6 清 hartreset 后释放", core_rst_n[0] === 1'b1);
    check("T6 pad hartreset_n[0]=1", tdt_dm_pad_hartreset_n[0] === 1'b1);

    // ---- T7 dmcontrol.ndmreset（复位系统、不复位 DM）----------------------
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0003);   // ndmreset=1
    repeat (8) @(posedge clk);
    check("T7 pad ndmreset_n=0", tdt_dm_pad_ndmreset_n === 1'b0);
    check("T7 核被复位", core_rst_n[0] === 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);   // 清 ndmreset
    repeat (8) @(posedge clk);
    check("T7 pad ndmreset_n=1", tdt_dm_pad_ndmreset_n === 1'b1);
    check("T7 核恢复运行（复位释放）", core_rst_n[0] === 1'b1);
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T7 ndmreset 未复位 DM（dmstatus.version=2）", rd32[3:0] == 4'd2);

    // ---- T8 halt → resume ------------------------------------------------
    repeat (200) @(posedge clk);                   // 让核跑起来
    dmi_write(10'(DM_DMCONTROL), 32'h8000_0001);   // haltreq
    poll_halted("re-halt", hok);
    check("T8 再次 halt", hok);
    instret0 = core_instret[0];
    dmi_write(10'(DM_DMCONTROL), 32'h4000_0001);   // resumereq
    for (int i = 0; i < 64; i++) begin
      dmi_read(10'(DM_DMSTATUS), rd32);
      if (rd32[16] === 1'b1) break;
      repeat (8) @(posedge clk);
    end
    check("T8 anyresumeack=1", rd32[16] === 1'b1);
    check("T8 resume 后 anyhalted=0", rd32[8] === 1'b0);
    repeat (200) @(posedge clk);
    instret1 = core_instret[0];
    $display("     instret: %0d -> %0d", instret0, instret1);
    check("T8 resume 后继续退休", instret1 > instret0);

    // ---- T9 dmactive=0 ---------------------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0000);
    dmi_read(10'(DM_HALTSUM0), rd32);
    check("T9 dmactive=0 → haltsum0=0", rd32 === 32'd0);

    // ---- 收尾 -------------------------------------------------------------
    repeat (4) @(posedge clk);
    $display("== tb_soc_debug done: checks=%0d errors=%0d ==", checks, errors);
    if (errors == 0) $display("RESULT tb_soc_debug PASS");
    else             $display("RESULT tb_soc_debug FAIL");
    $finish;
  end

  // 看门狗：任何握手挂死都表现为无 PASS 行（run 脚本判 FAIL）
  initial begin
    #20_000_000;
    $display("TIMEOUT tb_soc_debug (checks=%0d errors=%0d)", checks, errors);
    $display("RESULT tb_soc_debug FAIL");
    $finish;
  end

endmodule
