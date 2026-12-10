// =============================================================================
// tb_soc_pic_smoke — 核级中断冒烟：openpif_core_top + openpif_pic_top + RAM
//
// 目的（spec/ip/interrupt_bus.md §3.1，集成手册 §7）
//   1) 核经自己的 AXI 主口配置 PLIC（PRIO/IE/TH）、读 CLAIM、写 COMPLETE；
//   2) MEIP 让核从 WFI 醒来并进 M 态外部中断 trap（mcause=0x800000000000000B）；
//   3) CLINT MTIMECMP 到期产生 MTIP，再次唤醒 WFI（mcause=…07）。
//
// 结构
//   u_core  openpif_core_top（1 hart，boot PC 0x8000_0000）
//   u_shim  soc_pic_shim：PIC 窗口 → u_pic（32 bit AXI），其余 → u_ram
//   u_pic   openpif_pic_top（N_SRC=1024，PLIC 0x0C00_0000 / CLINT 0x0200_0000）
//   u_ram   cluster_axi_ram（PORTS=1，DRAM 16 MB，tohost 0x8000_1000）
//
// 程序（pic_smoke.S）用 tohost 与 TB 握手：
//   0xABCD = 已配置完中断、准备 WFI；TB 收到后给 PLIC 源 1 一个脉冲；
//   0x1    = PASS；0xDEAD = FAIL。
//
// 用法: bash verification/tb/integration/soc_smoke/run.sh [--max-cycles N]
// @spec-ref spec/ip/interrupt_bus.md §3.1（分发规则、WFI 唤醒）
// @spec-ref spec/design/assumptions.md#A-204（WFI 用原始 pending 唤醒）
// =============================================================================

`timescale 1ns/1ps

module tb_soc_pic_smoke;

  localparam int unsigned PA_W   = 40;
  localparam int unsigned ID_W   = 4;
  localparam int unsigned N_SRC  = 1024;
  localparam logic [39:0] PLIC_BASE  = 40'h00_0C00_0000;
  localparam logic [39:0] CLINT_BASE = 40'h00_0200_0000;
  localparam int unsigned RESET_CYCLES = 16;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- plusargs / 计数 ------------------------------------------------------
  longint unsigned max_cycles = 400_000;
  longint unsigned cyc = 0;
  string hex_path;

  // ---- core AXI 主口 --------------------------------------------------------
  logic [ID_W-1:0] m_arid;
  logic [PA_W-1:0] m_araddr;
  logic [7:0]      m_arlen;
  logic [2:0]      m_arsize;
  logic [1:0]      m_arburst;
  logic            m_arvalid;
  logic            m_arready;
  logic [ID_W-1:0] m_rid;
  logic [127:0]    m_rdata;
  logic [3:0]      m_rresp;
  logic            m_rlast;
  logic            m_rvalid;
  logic            m_rready;

  logic [ID_W-1:0] m_awid;
  logic [PA_W-1:0] m_awaddr;
  logic [7:0]      m_awlen;
  logic [2:0]      m_awsize;
  logic [1:0]      m_awburst;
  logic            m_awvalid;
  logic            m_awready;
  logic [127:0]    m_wdata;
  logic [15:0]     m_wstrb;
  logic            m_wlast;
  logic            m_wvalid;
  logic            m_wready;
  logic [ID_W-1:0] m_bid;
  logic [1:0]      m_bresp;
  logic            m_bvalid;
  logic            m_bready;

  // ---- shim ↔ PIC -----------------------------------------------------------
  logic [ID_W-1:0] p_arid, p_rid, p_awid, p_bid;
  logic [31:0]     p_araddr, p_rdata, p_awaddr, p_wdata;
  logic [3:0]      p_wstrb;
  logic [7:0]      p_arlen, p_awlen;
  logic [2:0]      p_arsize, p_awsize, p_arprot, p_awprot;
  logic [1:0]      p_arburst, p_awburst, p_aruser, p_awuser;
  logic            p_arvalid, p_arready, p_rlast, p_rvalid, p_rready;
  logic [1:0]      p_rresp, p_bresp;
  logic            p_awvalid, p_awready, p_wlast, p_wvalid, p_wready;
  logic            p_bvalid, p_bready;

  // ---- shim ↔ RAM -----------------------------------------------------------
  logic [ID_W-1:0] s_arid, s_rid, s_awid, s_bid;
  logic [PA_W-1:0] s_araddr, s_awaddr;
  logic [7:0]      s_arlen, s_awlen;
  logic [2:0]      s_arsize, s_awsize;
  logic [1:0]      s_arburst, s_awburst;
  logic            s_arvalid, s_arready, s_rlast, s_rvalid, s_rready;
  logic [127:0]    s_rdata, s_wdata;
  logic [1:0]      s_rresp, s_bresp;
  logic [15:0]     s_wstrb;
  logic            s_awvalid, s_awready, s_wlast, s_wvalid, s_wready;
  logic            s_bvalid, s_bready;

  logic [0:0]        toh_hit;
  logic [0:0][63:0]  toh_data;

  // ---- 中断 / 计时 ----------------------------------------------------------
  logic [63:0]     mtime_q;
  logic [16:0]     irq_src;
  logic [5:0]      pic_irq;
  logic [N_SRC-1:0] pic_src;
  logic            src_r;
  logic            armed_seen, src_sent, pass_seen, fail_seen;
  logic [63:0]     mcause_q;

  assign pic_src = {{(N_SRC-2){1'b0}}, src_r, 1'b0};   // bit1 = PLIC source 1

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  always_comb begin
    irq_src    = 17'd0;
    irq_src[1]  = pic_irq[4];   // SSIP
    irq_src[3]  = pic_irq[1];   // MSIP
    irq_src[5]  = pic_irq[5];   // STIP
    irq_src[7]  = pic_irq[2];   // MTIP
    irq_src[9]  = pic_irq[3];   // SEIP
    irq_src[11] = pic_irq[0];   // MEIP
  end

  // ===========================================================================
  // DUT
  // ===========================================================================
  openpif_core_top #(.BOOT_PC_DFLT(64'h0000_0000_8000_0000)) u_core (
    .clk_i            (clk),
    .sys_clk_i        (clk),
    .rst_n            (rst_n),
    .boot_pc_i        (64'h0000_0000_8000_0000),
    .irq_src_i        (irq_src),
    .mtime_i          (mtime_q),
    .dbg_req_i        (1'b0),
    .lpmd_b_o         (),
    .l2_busy_o        (),
    .l2cache_flush_req_i (1'b0),
    .l2cache_flush_done_o (),
    .l2cache_init_disable_i (1'b0),
    .mdbgen_i         (1'b1),
    .zdbgen_i         (16'hFFFF),
    .zoneid_o         (),
    .par_violation_o  (),
    .dbg_halt_i       (1'b0),

    .m_arid           (m_arid),
    .m_araddr         (m_araddr),
    .m_arlen          (m_arlen),
    .m_arsize         (m_arsize),
    .m_arburst        (m_arburst),
    .m_arlock         (),
    .m_arcache        (),
    .m_arprot         (),
    .m_ardomain       (),
    .m_arsnoop        (),
    .m_arvalid        (m_arvalid),
    .m_arready        (m_arready),
    .m_rid            (m_rid),
    .m_rdata          (m_rdata),
    .m_rresp          (m_rresp),
    .m_rlast          (m_rlast),
    .m_rvalid         (m_rvalid),
    .m_rready         (m_rready),

    .m_awid           (m_awid),
    .m_awaddr         (m_awaddr),
    .m_awlen          (m_awlen),
    .m_awsize         (m_awsize),
    .m_awburst        (m_awburst),
    .m_awlock         (),
    .m_awcache        (),
    .m_awprot         (),
    .m_awbar          (),
    .m_awdomain       (),
    .m_awsnoop        (),
    .m_awvalid        (m_awvalid),
    .m_awready        (m_awready),
    .m_wdata          (m_wdata),
    .m_wstrb          (m_wstrb),
    .m_wlast          (m_wlast),
    .m_wvalid         (m_wvalid),
    .m_wready         (m_wready),
    .m_bid            (m_bid),
    .m_bresp          (m_bresp),
    .m_bvalid         (m_bvalid),
    .m_bready         (m_bready),
    .mcause_o         (mcause_q)
  );

  soc_pic_shim #(
    .PA_W       (PA_W),
    .ID_W       (ID_W),
    .PLIC_BASE  (PLIC_BASE),
    .CLINT_BASE (CLINT_BASE)
  ) u_shim (
    .clk (clk), .rst_n (rst_n),
    .c_arid (m_arid), .c_araddr (m_araddr), .c_arlen (m_arlen),
    .c_arsize (m_arsize), .c_arburst (m_arburst), .c_arvalid (m_arvalid),
    .c_arready (m_arready), .c_rid (m_rid), .c_rdata (m_rdata),
    .c_rresp (m_rresp), .c_rlast (m_rlast), .c_rvalid (m_rvalid),
    .c_rready (m_rready),
    .c_awid (m_awid), .c_awaddr (m_awaddr), .c_awlen (m_awlen),
    .c_awsize (m_awsize), .c_awburst (m_awburst), .c_awvalid (m_awvalid),
    .c_awready (m_awready), .c_wdata (m_wdata), .c_wstrb (m_wstrb),
    .c_wlast (m_wlast), .c_wvalid (m_wvalid), .c_wready (m_wready),
    .c_bid (m_bid), .c_bresp (m_bresp), .c_bvalid (m_bvalid),
    .c_bready (m_bready),

    .p_arid (p_arid), .p_araddr (p_araddr), .p_arlen (p_arlen),
    .p_arsize (p_arsize), .p_arburst (p_arburst), .p_arprot (p_arprot),
    .p_aruser (p_aruser), .p_arvalid (p_arvalid), .p_arready (p_arready),
    .p_rid (p_rid), .p_rdata (p_rdata), .p_rresp (p_rresp),
    .p_rlast (p_rlast), .p_rvalid (p_rvalid), .p_rready (p_rready),
    .p_awid (p_awid), .p_awaddr (p_awaddr), .p_awlen (p_awlen),
    .p_awsize (p_awsize), .p_awburst (p_awburst), .p_awprot (p_awprot),
    .p_awuser (p_awuser), .p_awvalid (p_awvalid), .p_awready (p_awready),
    .p_wdata (p_wdata), .p_wstrb (p_wstrb), .p_wlast (p_wlast),
    .p_wvalid (p_wvalid), .p_wready (p_wready),
    .p_bid (p_bid), .p_bresp (p_bresp), .p_bvalid (p_bvalid),
    .p_bready (p_bready),

    .r_arid (s_arid), .r_araddr (s_araddr), .r_arlen (s_arlen),
    .r_arsize (s_arsize), .r_arburst (s_arburst), .r_arvalid (s_arvalid),
    .r_arready (s_arready), .r_rid (s_rid), .r_rdata (s_rdata),
    .r_rresp (s_rresp), .r_rlast (s_rlast), .r_rvalid (s_rvalid),
    .r_rready (s_rready),
    .r_awid (s_awid), .r_awaddr (s_awaddr), .r_awlen (s_awlen),
    .r_awsize (s_awsize), .r_awburst (s_awburst), .r_awvalid (s_awvalid),
    .r_awready (s_awready), .r_wdata (s_wdata), .r_wstrb (s_wstrb),
    .r_wlast (s_wlast), .r_wvalid (s_wvalid), .r_wready (s_wready),
    .r_bid (s_bid), .r_bresp (s_bresp), .r_bvalid (s_bvalid),
    .r_bready (s_bready)
  );

  openpif_pic_top #(
    .N_CORES        (1),
    .N_SRC          (N_SRC),
    .ADDR_W         (32),
    .ID_W           (ID_W),
    .PLIC_BASE      (32'h0C00_0000),
    .CLINT_BASE     (32'h0200_0000),
    .MTIME_INTERNAL (1'b0),
    .USE_AXUSER     (1'b0)
  ) u_pic (
    .clk (clk), .rst_n (rst_n),
    .s_axi_awid (p_awid), .s_axi_awaddr (p_awaddr), .s_axi_awlen (p_awlen),
    .s_axi_awsize (p_awsize), .s_axi_awburst (p_awburst),
    .s_axi_awprot (p_awprot), .s_axi_awuser (p_awuser),
    .s_axi_awvalid (p_awvalid), .s_axi_awready (p_awready),
    .s_axi_wdata (p_wdata), .s_axi_wstrb (p_wstrb), .s_axi_wlast (p_wlast),
    .s_axi_wvalid (p_wvalid), .s_axi_wready (p_wready),
    .s_axi_bid (p_bid), .s_axi_bresp (p_bresp), .s_axi_bvalid (p_bvalid),
    .s_axi_bready (p_bready),
    .s_axi_arid (p_arid), .s_axi_araddr (p_araddr), .s_axi_arlen (p_arlen),
    .s_axi_arsize (p_arsize), .s_axi_arburst (p_arburst),
    .s_axi_arprot (p_arprot), .s_axi_aruser (p_aruser),
    .s_axi_arvalid (p_arvalid), .s_axi_arready (p_arready),
    .s_axi_rid (p_rid), .s_axi_rdata (p_rdata), .s_axi_rresp (p_rresp),
    .s_axi_rlast (p_rlast), .s_axi_rvalid (p_rvalid), .s_axi_rready (p_rready),
    .src_i (pic_src), .src_pulse_i ({{(N_SRC-2){1'b0}}, 2'b10}),
    .sys_cnt_i (mtime_q), .clint_ee_i (1'b1), .stce_i (1'b0),
    .irq_o (pic_irq), .par_violation_o ()
  );

  cluster_axi_ram #(
    .PORTS      (1),
    .DRAM_BYTES (16 * 1024 * 1024),
    .LOW_BYTES  (64 * 1024),
    .LAT        (1)
  ) u_ram (
    .clk_i (clk), .rst_n (rst_n),
    .s_arid ({s_arid}), .s_araddr ({s_araddr}), .s_arlen ({s_arlen}),
    .s_arsize ({s_arsize}), .s_arburst ({s_arburst}),
    .s_arvalid ({s_arvalid}), .s_arready ({s_arready}),
    .s_rid ({s_rid}), .s_rdata ({s_rdata}), .s_rresp ({s_rresp}),
    .s_rlast ({s_rlast}), .s_rvalid ({s_rvalid}), .s_rready ({s_rready}),
    .s_awid ({s_awid}), .s_awaddr ({s_awaddr}), .s_awlen ({s_awlen}),
    .s_awsize ({s_awsize}), .s_awburst ({s_awburst}),
    .s_awvalid ({s_awvalid}), .s_awready ({s_awready}),
    .s_wdata ({s_wdata}), .s_wstrb ({s_wstrb}), .s_wlast ({s_wlast}),
    .s_wvalid ({s_wvalid}), .s_wready ({s_wready}),
    .s_bid ({s_bid}), .s_bresp ({s_bresp}), .s_bvalid ({s_bvalid}),
    .s_bready ({s_bready}),
    .tohost_hit_o (toh_hit), .tohost_data_o (toh_data),
    .dbg_pa0 (40'd0), .dbg_pa1 (40'd0),
    .dbg_data0 (), .dbg_data1 ()
  );

  // ===========================================================================
  // 程序 / TB 握手
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      armed_seen <= 1'b0;
      src_sent   <= 1'b0;
      src_r      <= 1'b0;
      pass_seen  <= 1'b0;
      fail_seen  <= 1'b0;
      cyc        <= 0;
    end else begin
      cyc <= cyc + 1;
      src_r <= 1'b0;

      if (toh_hit[0]) begin
        $display("SOC_PIC_TOHOST value=0x%08x t=%0t", toh_data[0][31:0], $time);
        if (toh_data[0][31:0] == 32'h0000_ABCD) armed_seen <= 1'b1;
        if (toh_data[0][31:0] == 32'h0000_0001) pass_seen  <= 1'b1;
        if (toh_data[0][31:0] == 32'h0000_DEAD) fail_seen  <= 1'b1;
      end
      // 配置完成后给 PLIC 源 1 一个单拍脉冲（src_pulse=1 的脉冲源）
      if (armed_seen && !src_sent) begin
        src_sent <= 1'b1;
        src_r    <= 1'b1;
      end
      if (cyc > max_cycles && !pass_seen && !fail_seen) begin
        $display("SOC_PIC: TIMEOUT after %0d cycles (mcause=0x%h)",
                 cyc, mcause_q);
        $display("RESULT tb_soc_pic_smoke FAIL timeout");
        $finish;
      end
    end
  end

  initial begin
    if (!$value$plusargs("hex=%s", hex_path)) begin
      $display("TB_SOC_PIC: FATAL no +hex=<image>");
      $finish;
    end
    if ($value$plusargs("max_cycles=%d", max_cycles)) begin end
    repeat (RESET_CYCLES) @(posedge clk);
    rst_n <= 1'b1;
    wait (pass_seen || fail_seen);
    if (pass_seen) $display("RESULT tb_soc_pic_smoke PASS");
    else           $display("RESULT tb_soc_pic_smoke FAIL (mcause=0x%h)", mcause_q);
    $finish;
  end

endmodule
