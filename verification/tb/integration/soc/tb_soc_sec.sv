// =============================================================================
// tb_soc_sec — SoC 数据面安全接入段（IOPMP / Zone / TEE）的最小集成用例
//
// DUT  `openpif_soc_fabric`（N_CORES=1，IOPMP_EN=1，ZONE_EN=1，TEE_EXT=1）
//      —— 这是 SoC 数据面（核主口 → 分路 → 合并 → 安全段 → 系统主口）的真实
//      接线；SoC 顶层只把它接上 pad 与复位控制器，行为由本 TB 直接覆盖。
// 从端  `cluster_axi_ram`：DRAM 0x8000_0000 + 16 MB，提供 AXI4 从端与读数据。
//
// 检查（每条打印 `SEC_CHECK PASS/FAIL <name>`）
//   Z1  Zone 属性直通：核 zoneid=5 → 系统主口 ARZONEID=5（握手拍）
//   Z2  ZONE_EN 生效：属性随 zoneid 变化（再测 9）
//   I1  IOPMP 默认旁路：CFG.en=0 时不在允许区也放行
//   I2  IOPMP 允许：配置后 0x8000_0000 读 OKAY 且到达 RAM
//   I3  IOPMP 拒绝：0x8000_2000 读 DECERR，且未到达 RAM
//   I4  IOPMP 违规记录：ERRINFO.V=1、ERRADDR=0x8000_2000、中断电平=1
//   T1  TEE 调试口拒绝：DBG_EN=1、zdbgen=0、dbg=1 → DECERR 且未到达 RAM
//   T2  TEE 违规粘滞：STATUS=1；写 1 清后 =0
//   T3  TEE 放行：mdbgen=1（同 zone/同调试口）→ OKAY 且到达 RAM
//   T4  TEE S/U 鉴权：AUTH_EN=1、prot[0]=0 → 拒绝；prot[0]=1（M）→ 放行
//   P1  PIC TEE：TEE_CTRL.PAR_INJ → par_violation_o=1；TEE_STATUS 写 1 清
//
// 判据：`RESULT tb_soc_sec PASS`（errors=0）。
//
// @spec-ref spec/ip/iopmp.md §3.4 §3.7（错误响应 / 验收判据）
// @spec-ref spec/ip/zone.md（Z-L2/Z-L3）
// =============================================================================
`timescale 1ns/1ps

module tb_soc_sec #(
    // 参数档：默认 1/1/1 = 安全段全开；全 0 时只跑「默认路径」自检（B 组）
    parameter bit IOPMP_EN = 1'b1,
    parameter bit ZONE_EN  = 1'b1,
    parameter bit TEE_EXT  = 1'b1
);
  import openpif_params_pkg::*;

  localparam int unsigned N_CORES = 1;
  localparam int unsigned N_SRC   = 64;
  localparam int unsigned PA_W    = 40;
  localparam int unsigned ID_W    = 4;
  localparam int unsigned HALF_NS = 5;
  localparam logic [31:0] PLIC_BASE  = 32'h0C00_0000;
  localparam logic [31:0] CLINT_BASE = 32'h0200_0000;
  localparam logic [39:0] DRAM_BASE  = 40'h00_8000_0000;
  localparam logic [39:0] IOPMP_CSR  = 40'h00_0D00_0000;
  localparam logic [39:0] TEE_CSR    = 40'h00_0D00_1000;
  localparam logic [39:0] PLIC_TEE   = 40'h00_0C18_2000;  // PLIC_BASE + 0x18_2000

  // ---- 时钟 / 复位 ---------------------------------------------------------
  logic clk = 1'b0;
  always #(HALF_NS) clk = ~clk;
  logic rst_n;

  // ---- 核侧 AXI4 主口（TB 驱动）-------------------------------------------
  logic [ID_W-1:0]  c_arid, c_awid, c_bid;
  logic [PA_W-1:0]  c_araddr, c_awaddr;
  logic [7:0]       c_arlen, c_awlen;
  logic [2:0]       c_arsize, c_awsize, c_arprot, c_awprot, c_awbar;
  logic [1:0]       c_arburst, c_awburst, c_ardomain, c_awdomain;
  logic [3:0]       c_arcache, c_awcache, c_arsnoop, c_awsnoop;
  logic             c_arlock, c_awlock;
  logic             c_arvalid, c_awvalid, c_wvalid, c_rready, c_bready;
  logic [ID_W-1:0]  c_rid;
  logic [127:0]     c_rdata, c_wdata;
  logic [15:0]      c_wstrb;
  logic [3:0]       c_rresp;
  logic             c_rlast, c_rvalid, c_wlast, c_bvalid;
  logic [1:0]       c_bresp;
  logic             c_arready, c_awready, c_wready;

  // ---- Zone / TEE 输入 -----------------------------------------------------
  logic [N_CORES-1:0][3:0] c_zoneid;
  logic [N_CORES-1:0]      c_dbg;
  logic                    mdbgen, zdbgen_en;
  logic [15:0]             zdbgen;
  logic                    tee_viol, par_violation, iopmp_irq;
  logic [6*N_CORES-1:0]    irq_o;

  // ---- 系统主口 → RAM ------------------------------------------------------
  logic [ID_W-1:0]  m_arid, m_awid, m_rid, m_bid;
  logic [PA_W-1:0]  m_araddr, m_awaddr;
  logic [7:0]       m_arlen, m_awlen;
  logic [2:0]       m_arsize, m_awsize, m_arprot, m_awprot, m_awbar;
  logic [1:0]       m_arburst, m_awburst, m_ardomain, m_awdomain;
  logic [3:0]       m_arcache, m_awcache, m_arsnoop, m_awsnoop;
  logic             m_arlock, m_awlock;
  logic             m_arvalid, m_awvalid, m_wvalid, m_rready, m_bready;
  logic [127:0]     m_rdata, m_wdata;
  logic [15:0]      m_wstrb;
  logic [3:0]       m_rresp, m_arzoneid, m_awzoneid;
  logic [1:0]       m_bresp;
  // RAM 从端只回 2 bit RESP；ACE-lite 主口高 2 bit 补 0（与 tb_soc 同口径）
  logic [1:0]       ram_rresp;
  logic             m_rlast, m_rvalid, m_wlast, m_bvalid;
  logic             m_arready, m_awready, m_wready;

  logic [63:0] sys_cnt;
  logic        ram_ar_hit;

  assign m_rresp = {2'b00, ram_rresp};

  // 观测：Zone 属性握采样 / RAM 是否收到 AR
  logic [3:0]  zoneid_seen;
  int          ram_ar_cnt;
  int          ram_aw_cnt;
  int          errors;
  logic [1:0]  last_bresp;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) sys_cnt <= 64'd0;
    else        sys_cnt <= sys_cnt + 64'd1;
  end

  // ===========================================================================
  // DUT
  // ===========================================================================
  openpif_soc_fabric #(
    .N_CORES       (N_CORES),
    .N_SRC         (N_SRC),
    .PLIC_BASE     (PLIC_BASE),
    .CLINT_BASE    (CLINT_BASE),
    .PLIC_SIZE     (4 * 1024 * 1024),
    .CLINT_SIZE    (64 * 1024),
    .IOPMP_EN      (IOPMP_EN),
    .IOPMP_BASE    (32'h0D00_0000),
    .IOPMP_SRC_ID  (0),
    .IOPMP_PLIC_SRC(2),
    .ZONE_EN       (ZONE_EN),
    .TEE_CFG_BASE  (32'h0D00_1000),
    .TEE_EXT       (TEE_EXT)
  ) dut (
    .clk (clk), .rst_n (rst_n),

    .c_arid (c_arid), .c_araddr (c_araddr), .c_arlen (c_arlen),
    .c_arsize (c_arsize), .c_arburst (c_arburst), .c_arlock (c_arlock),
    .c_arcache (c_arcache), .c_arprot (c_arprot), .c_ardomain (c_ardomain),
    .c_arsnoop (c_arsnoop), .c_arvalid (c_arvalid), .c_arready (c_arready),
    .c_rid (c_rid), .c_rdata (c_rdata), .c_rresp (c_rresp),
    .c_rlast (c_rlast), .c_rvalid (c_rvalid), .c_rready (c_rready),

    .c_awid (c_awid), .c_awaddr (c_awaddr), .c_awlen (c_awlen),
    .c_awsize (c_awsize), .c_awburst (c_awburst), .c_awlock (c_awlock),
    .c_awcache (c_awcache), .c_awprot (c_awprot), .c_awbar (c_awbar),
    .c_awdomain (c_awdomain), .c_awsnoop (c_awsnoop),
    .c_awvalid (c_awvalid), .c_awready (c_awready),
    .c_wdata (c_wdata), .c_wstrb (c_wstrb), .c_wlast (c_wlast),
    .c_wvalid (c_wvalid), .c_wready (c_wready),
    .c_bid (c_bid), .c_bresp (c_bresp), .c_bvalid (c_bvalid),
    .c_bready (c_bready),

    .c_zoneid (c_zoneid), .c_dbg (c_dbg),
    .mdbgen_i (mdbgen), .zdbgen_i (zdbgen),

    .irq_src_i ({(N_SRC){1'b0}}), .irq_src_pulse_i ({(N_SRC){1'b0}}),
    .sys_cnt_i (sys_cnt), .irq_o (irq_o),
    .par_violation_o (par_violation), .tee_viol_o (tee_viol),
    .iopmp_irq_o (iopmp_irq),

    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
    .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
    .m_arcache (m_arcache), .m_arprot (m_arprot), .m_ardomain (m_ardomain),
    .m_arsnoop (m_arsnoop), .m_arzoneid (m_arzoneid),
    .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp),
    .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (m_rready),

    .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
    .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
    .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
    .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
    .m_awzoneid (m_awzoneid),
    .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
    .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid),
    .m_bready (m_bready)
  );

  // ===========================================================================
  // 平台 RAM（系统主口从端）
  // ===========================================================================
  logic [0:0]       toh_hit;
  logic [0:0][63:0] toh_data;
  logic [0:0]       ram_irq;

  cluster_axi_ram #(
    .PORTS      (1),
    .DRAM_BYTES (16 * 1024 * 1024),
    .LOW_BYTES  (64 * 1024),
    .LAT        (1)
  ) u_ram (
    .clk_i (clk), .rst_n (rst_n),
    .s_arid ({m_arid}), .s_araddr ({m_araddr}), .s_arlen ({m_arlen}),
    .s_arsize ({m_arsize}), .s_arburst ({m_arburst}),
    .s_arvalid ({m_arvalid}), .s_arready ({m_arready}),
    .s_rid ({m_rid}), .s_rdata ({m_rdata}), .s_rresp (ram_rresp),
    .s_rlast ({m_rlast}), .s_rvalid ({m_rvalid}), .s_rready ({m_rready}),
    .s_arlock ({m_arlock}),
    .s_awid ({m_awid}), .s_awaddr ({m_awaddr}), .s_awlen ({m_awlen}),
    .s_awsize ({m_awsize}), .s_awburst ({m_awburst}),
    .s_awvalid ({m_awvalid}), .s_awready ({m_awready}),
    .s_awlock ({m_awlock}),
    .s_wdata ({m_wdata}), .s_wstrb ({m_wstrb}), .s_wlast ({m_wlast}),
    .s_wvalid ({m_wvalid}), .s_wready ({m_wready}),
    .s_bid ({m_bid}), .s_bresp ({m_bresp}), .s_bvalid ({m_bvalid}),
    .s_bready ({m_bready}),
    .tohost_hit_o (toh_hit), .tohost_data_o (toh_data),
    .irq_req_o (ram_irq),
    .dbg_pa0 (40'd0), .dbg_pa1 (40'd0),
    .dbg_data0 (), .dbg_data1 ()
  );

  // 系统主口 AR 计数（IOPMP/TEE 拒绝时不应增加）
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ram_ar_cnt <= 0;
    else if (m_arvalid && m_arready) ram_ar_cnt <= ram_ar_cnt + 1;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ram_aw_cnt <= 0;
    else if (m_awvalid && m_awready) ram_aw_cnt <= ram_aw_cnt + 1;
  end

  // Zone 属性握手采样
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) zoneid_seen <= 4'd0;
    else if (m_arvalid && m_arready) zoneid_seen <= m_arzoneid;
  end

  // ===========================================================================
  // AXI4 主口任务
  // ===========================================================================
  task automatic drive_idle;
    c_arvalid = 1'b0; c_awvalid = 1'b0; c_wvalid = 1'b0;
    c_rready  = 1'b0; c_bready  = 1'b0;
  endtask

  // 把手握等待做成「negedge 采样 → 下一个 posedge 成交」：ready 可能只因上一拍
  // 成交而被拉低，故必须在驱动 valid 的同一 negedge 先判一次。
  task automatic settle;
    #1;
  endtask


  task automatic axi_write(input logic [PA_W-1:0] addr,
                           input logic [127:0]    data,
                           input logic [15:0]     strb);
    @(negedge clk);
    c_awid = '0; c_awaddr = addr; c_awlen = 8'd0; c_awsize = 3'b100;
    c_awburst = 2'b01; c_awlock = 1'b0; c_awcache = 4'd0; c_awprot = 3'd0;
    c_awbar = 3'd0; c_awdomain = 2'd0; c_awsnoop = 4'd0; c_awvalid = 1'b1;
    settle();
    while (!c_awready) begin @(negedge clk); settle(); end
    @(posedge clk); @(negedge clk);   // AW 成交
    c_awvalid = 1'b0;

    c_wdata = data; c_wstrb = strb; c_wlast = 1'b1; c_wvalid = 1'b1;
    settle();
    while (!c_wready) begin @(negedge clk); settle(); end
    @(posedge clk); @(negedge clk);   // W 成交
    c_wvalid = 1'b0;

    forever begin
      @(negedge clk); settle();
      if (c_bvalid) begin
        last_bresp = c_bresp;
        c_bready = 1'b1;
        @(posedge clk);
        @(negedge clk);
        c_bready = 1'b0;
        break;
      end
    end
  endtask

  task automatic axi_read(input  logic [PA_W-1:0] addr,
                          input  logic [7:0]      len,
                          input  logic [2:0]      size,
                          input  logic [2:0]      prot,
                          output logic [127:0]    data,
                          output logic [3:0]      resp);
    logic last;
    @(negedge clk);
    c_arid = '0; c_araddr = addr; c_arlen = len; c_arsize = size;
    c_arburst = 2'b01; c_arprot = prot; c_arlock = 1'b0;
    c_arcache = 4'd0; c_ardomain = 2'd0; c_arsnoop = 4'd0; c_arvalid = 1'b1;
    settle();
    while (!c_arready) begin @(negedge clk); settle(); end
    @(posedge clk); @(negedge clk);   // AR 成交
    c_arvalid = 1'b0;

    forever begin
      @(negedge clk); settle();
      if (c_rvalid) begin
        data = c_rdata; resp = c_rresp;
        last = c_rlast;
        c_rready = 1'b1;
        @(posedge clk);
        @(negedge clk);
        c_rready = 1'b0;
        if (last) break;
      end
    end
  endtask

  // ---- CSR 单字访问（核 side 的 NC 口径：16 B 对齐 AW + strobe lane）-------
  task automatic csr_write(input logic [PA_W-1:0] addr, input logic [31:0] wdata);
    logic [127:0] d128;
    logic [15:0]  s16;
    automatic int lane = addr[3:2];
    d128 = 128'd0;
    s16  = 16'd0;
    d128[32*lane +: 32] = wdata;
    s16[4*lane +: 4]    = 4'hF;
    axi_write({addr[PA_W-1:4], 4'b0000}, d128, s16);
  endtask

  task automatic csr_read(input logic [PA_W-1:0] addr, output logic [31:0] rdata,
                          output logic [3:0] resp);
    logic [127:0] d128;
    automatic int lane = addr[3:2];
    axi_read(addr, 8'd0, 3'b100, 3'b000, d128, resp);
    rdata = d128[32*lane +: 32];
  endtask

  // ---- 数据面读（DRAM）-----------------------------------------------------
  task automatic mem_read(input  logic [PA_W-1:0] addr,
                          output logic [127:0]    data,
                          output logic [3:0]      resp,
                          input  logic [2:0]      prot = 3'b000);
    axi_read(addr, 8'd0, 3'b100, prot, data, resp);
  endtask

  // ---- 判据 ----------------------------------------------------------------
  task automatic check(input string name, input logic cond);
    if (cond) $display("SEC_CHECK PASS %s", name);
    else begin
      $display("SEC_CHECK FAIL %s", name);
      errors = errors + 1;
    end
  endtask

  // ===========================================================================
  // 主激励
  // ===========================================================================
  logic [127:0] rdata;
  logic [3:0]   rresp;
  logic [31:0]  r32;
  logic [31:0]  r32b;
  int           ar_before;

  initial begin
    errors = 0;
    rst_n  = 1'b0;
    drive_idle();
    c_zoneid[0] = 4'd0;
    c_dbg[0]    = 1'b0;
    mdbgen      = 1'b0;
    zdbgen      = 16'h0000;

    repeat (8) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    // ---------------------------------------------------------------------
    // 参数档：IOPMP_EN/ZONE_EN/TEE_EXT 全 0 时走「默认路径」自检
    //   （三级不例化，系统主口逐位直连；属性/中断/篡改指示恒 0）
    // ---------------------------------------------------------------------
    if (!(IOPMP_EN || ZONE_EN || TEE_EXT)) begin
      c_zoneid[0] = 4'd5;           // ZONE_EN=0 ⇒ 属性仍应为 0
      c_dbg[0]    = 1'b1;
      mdbgen      = 1'b0;
      zdbgen      = 16'h0000;

      ar_before = ram_ar_cnt;
      mem_read(DRAM_BASE, rdata, rresp);
      check("B1 default_read_okay", (rresp[1:0] == 2'b00) &&
                                    (ram_ar_cnt == ar_before + 1));
      check("B2 default_zoneid_zero", zoneid_seen == 4'd0);

      axi_write(DRAM_BASE, 128'h0000_0000_0000_0000_CAFE_1234, 16'h000F);
      check("B3 default_write_okay", last_bresp == 2'b00);
      mem_read(DRAM_BASE, rdata, rresp);
      check("B4 default_write_readback", rdata[31:0] == 32'hCAFE_1234);

      check("B5 default_no_viol",
            (par_violation == 1'b0) && (tee_viol == 1'b0) && (iopmp_irq == 1'b0));

      repeat (4) @(posedge clk);
      if (errors == 0) $display("RESULT tb_soc_sec PASS");
      else             $display("RESULT tb_soc_sec FAIL (%0d)", errors);
      $finish;
    end

    // ---------------------------------------------------------------------
    // Z1/Z2：Zone 属性直通
    // ---------------------------------------------------------------------
    c_zoneid[0] = 4'd5;
    mem_read(DRAM_BASE, rdata, rresp);
    check("Z1 zone_attr_passthru_zone5", (zoneid_seen == 4'd5) && (rresp == 4'b0000));

    c_zoneid[0] = 4'd9;
    mem_read(DRAM_BASE + 40'h10, rdata, rresp);
    check("Z2 zone_attr_tracks_zone9", zoneid_seen == 4'd9);

    // ---------------------------------------------------------------------
    // I1：IOPMP 默认旁路（CFG.en=0）
    // ---------------------------------------------------------------------
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE + 40'h2000, rdata, rresp);
    check("I1 iopmp_bypass_default", (rresp[1:0] == 2'b00) &&
                                     (ram_ar_cnt > ar_before));

    // ---------------------------------------------------------------------
    // IOPMP 配置：src0 → MD0；MD0 = [0, 0x8000_1000)；ENTRY0 TOR R/W
    // ---------------------------------------------------------------------
    csr_write(IOPMP_CSR + 40'h020, 32'h0000_0000);   // MD
    csr_write(IOPMP_CSR + 40'h040, 32'h0080_0010);   // MDCFG0（key@4 KiB）
    csr_write(IOPMP_CSR + 40'h100, 32'h0000_000B);   // ENTRY0: R|W|A=TOR
    csr_write(IOPMP_CSR + 40'h104, 32'h0080_0010);   // ENTRY0 ADDR（TOR 上界）
    csr_write(IOPMP_CSR + 40'h108, 32'h0000_0001);   // ENTRY0 EN: src0
    csr_write(IOPMP_CSR + 40'h010, 32'h0000_0001);   // ERRCFG: IE=1
    csr_write(IOPMP_CSR + 40'h004, 32'h0000_0001);   // CFG: en=1

    // 回读 CFG / ENTRYNUM 确认配置落到 IOPMP（而非落进 RAM）
    csr_read(IOPMP_CSR + 40'h004, r32, rresp);
    check("I2a iopmp_cfg_readback", (rresp[1:0] == 2'b00) && (r32[0] == 1'b1));
    csr_read(IOPMP_CSR + 40'h008, r32, rresp);
    check("I2b iopmp_entrynum", r32 == 32'd16);

    // ---------------------------------------------------------------------
    // I2：允许区读 OKAY 且到达 RAM
    // ---------------------------------------------------------------------
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE, rdata, rresp);
    check("I2 iopmp_allow_in_region", (rresp[1:0] == 2'b00) &&
                                      (ram_ar_cnt == ar_before + 1));

    // ---------------------------------------------------------------------
    // I3/I4：拒绝区读 DECERR，不达 RAM，ERRINFO/中断记录
    // ---------------------------------------------------------------------
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE + 40'h2000, rdata, rresp);
    check("I3 iopmp_deny_out_region", (rresp[1:0] == 2'b11) &&
                                      (ram_ar_cnt == ar_before));
    repeat (2) @(posedge clk);
    csr_read(IOPMP_CSR + 40'h014, r32, rresp);
    check("I4a iopmp_errinfo_v", r32[0] == 1'b1);
    csr_read(IOPMP_CSR + 40'h018, r32, rresp);
    check("I4b iopmp_erraddr", r32 == 32'h8000_2000);
    check("I4c iopmp_irq_level", iopmp_irq == 1'b1);

    // ---------------------------------------------------------------------
    // I5：写路径 —— 允许区落盘并可回读；拒绝区 DECERR、不收 AW、不卡 W/B
    // ---------------------------------------------------------------------
    axi_write(DRAM_BASE, 128'h0000_0000_0000_0000_1234_5678, 16'h000F);
    check("I5a iopmp_allow_write", last_bresp == 2'b00);
    mem_read(DRAM_BASE, rdata, rresp);
    check("I5b iopmp_write_readback", rdata[31:0] == 32'h1234_5678);

    ar_before = ram_aw_cnt;
    axi_write(DRAM_BASE + 40'h2000, 128'hDEAD_BEEF, 16'hFFFF);
    check("I5c iopmp_deny_write", (last_bresp == 2'b11) &&
                                  (ram_aw_cnt == ar_before));

    // ---------------------------------------------------------------------
    // TEE 鉴权：DBG_EN=1；调试口 + zdbgen=0 → 拒绝
    // ---------------------------------------------------------------------
    csr_write(TEE_CSR + 40'h000, 32'h0000_0002);     // CTRL: DBG_EN=1
    csr_read (TEE_CSR + 40'h000, r32, rresp);
    check("T0 tee_ctrl_readback", (rresp[1:0] == 2'b00) && (r32[1:0] == 2'b10));

    c_dbg[0] = 1'b1;
    c_zoneid[0] = 4'd5;
    zdbgen = 16'h0000;
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE, rdata, rresp);
    check("T1 tee_dbg_denied", (rresp == 4'b0011) &&
                               (ram_ar_cnt == ar_before));

    // 写方向：拒绝时吸收 W 并回 B（不卡通道），且 AW 不达 RAM
    ar_before = ram_aw_cnt;
    axi_write(DRAM_BASE + 40'h10, 128'h0000_0000_0000_00AA, 16'h000F);
    check("T1b tee_dbg_write_denied", (last_bresp == 2'b11) &&
                                      (ram_aw_cnt == ar_before));

    csr_read(TEE_CSR + 40'h008, r32, rresp);
    check("T2a tee_status_viol", r32[0] == 1'b1);
    check("T2b tee_viol_o", tee_viol == 1'b1);

    csr_write(TEE_CSR + 40'h008, 32'h0000_0001);     // STATUS: W1C
    csr_read (TEE_CSR + 40'h008, r32, rresp);
    check("T2c tee_status_cleared", r32[0] == 1'b0);

    // ---------------------------------------------------------------------
    // T3：mdbgen=1 → 同请求放行
    // ---------------------------------------------------------------------
    mdbgen = 1'b1;
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE, rdata, rresp);
    check("T3 tee_mdbgen_allows", (rresp[1:0] == 2'b00) &&
                                   (ram_ar_cnt == ar_before + 1));
    mdbgen  = 1'b0;
    c_dbg[0] = 1'b0;

    // ---------------------------------------------------------------------
    // T4：AUTH_EN=1；非调试 S 态（prot[0]=0）拒绝，M（prot[0]=1）放行
    // ---------------------------------------------------------------------
    csr_write(TEE_CSR + 40'h000, 32'h0000_0001);     // CTRL: AUTH_EN=1
    ar_before = ram_ar_cnt;
    mem_read(DRAM_BASE, rdata, rresp, 3'b000);
    check("T4a tee_su_denied", (rresp == 4'b0011) && (ram_ar_cnt == ar_before));

    mem_read(DRAM_BASE, rdata, rresp, 3'b001);        // privileged
    check("T4b tee_m_allowed", (rresp[1:0] == 2'b00) &&
                               (ram_ar_cnt == ar_before + 1));
    csr_write(TEE_CSR + 40'h000, 32'h0000_0000);

    // ---------------------------------------------------------------------
    // P1：PIC TEE 扩展（TEE_CTRL.PAR_INJ → par_violation_o；TEE_STATUS W1C）
    // ---------------------------------------------------------------------
    csr_write(PLIC_TEE + 40'h0000, 32'h0000_0004);    // TEE_CTRL: PAR_INJ=1
    repeat (3) @(posedge clk);
    check("P1a pic_par_violation", par_violation == 1'b1);

    csr_write(PLIC_TEE + 40'h0000, 32'h0000_0000);    // TEE_CTRL: PAR_INJ=0
    csr_write(PLIC_TEE + 40'h0004, 32'h0000_0001);    // TEE_STATUS: W1C bit0
    repeat (3) @(posedge clk);
    check("P1b pic_par_violation_cleared", par_violation == 1'b0);

    // ---------------------------------------------------------------------
    repeat (4) @(posedge clk);
    if (errors == 0) $display("RESULT tb_soc_sec PASS");
    else             $display("RESULT tb_soc_sec FAIL (%0d)", errors);
    $finish;
  end

  initial begin
    repeat (12) @(posedge clk);
    repeat (100) begin
      @(negedge clk);
      $display("DBG t=%0t arv=%b arr=%b rrdy=%b m_rrdy=%b m_rv=%b m_arr=%b rv=%b",
               $time, c_arvalid, c_arready, c_rready, m_rready, m_rvalid, m_arready, c_rvalid);
    end
  end

  // 超时保护
  initial begin
    #2_000_000;
    $display("RESULT tb_soc_sec FAIL (timeout)");
    $finish;
  end

endmodule
