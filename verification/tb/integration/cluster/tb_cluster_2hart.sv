// tb_cluster_2hart.sv — 多 hart（I-168 / SI-A1+SI-A4）验证：`openpif_cluster`（N_CORES=2）
// + 一份共享存储
//
// 目的（判据全部落在 nc 窗口的观测槽，TB 直接回读）
//   1) cluster 顶层 + 两核 + 同一份存储可跑（接口/复位/启动/总线）；
//   2) 本单 strap/复位语义：T0a mhartid = HART_BASE+x；T0b 每核 rvba 取指
//      （0x8000_0000 / 0x8000_2000，首条退休 PC + 进度槽）；T0c 独立复位
//      （核 0 已跑时 pad_core_rst_b[1] 仍低）；T0d 复位顺序（SVA + 时钟沿）；
//   3) 微基准：T1 共享写；T2 nc 可见 / 可缓存不可见；T3 同址 AMO；
//      T4 他核 store 后本核 SC（全局监测器）。
//
// nc 窗口（0x0 起）：sysmap seg4 = ATTR_NC（c=0）⇒ LSU 走 nc 旁路，TB 可见；
// DRAM（0x8000_0000，c=1）的写停在核内 L1D/L2（写回），正是 T2b/T3b 要证明的。
//
// 槽位（PA，nc 窗口）：0x020/0x030 进度；0x040/0x048 mhartid；0x100/0x108 T1；
//   0x200/0x208/0x210 T2a；0x2F8/0x300/0x308/0x310/0x320/0x330 T2b；
//   0x400/0x410/0x418 T3a；0x420/0x428 T3b；0x500/0x510/0x518/0x520 T4。
//   可缓存行：0x8001_0200（T2b）、0x8001_0400（T3b）。
//
// 用法: bash verification/tb/integration/cluster/run.sh            # 汇编 + Verilator 构建 + 跑
//       ./simv +hex=<hex> +max_cycles=500000 +trace=1
//
// @spec-ref spec/design/microarch/system.md §10（复位向量）、§2（中断桩）
// @spec-ref spec/design/microarch/l2_bus.md §3（ACE/AXI 主口）、§7（写策略 write-back）
// @spec-ref spec/design/microarch/memory.md §8（LR/SC 本地监测器）、§13（PMA）
`timescale 1ns/1ps

module tb_cluster_2hart;

  localparam int unsigned N_HART   = 2;
  localparam int unsigned HALF_NS  = 5;                 // 100 MHz
  localparam int unsigned RESET_CYCLES = 16;
  localparam logic [63:0] BOOT_PC0 = 64'h0000_0000_8000_0000;
  localparam logic [63:0] BOOT_PC1 = 64'h0000_0000_8000_2000;
  localparam longint unsigned MAX_CYC_DEF = 600_000;

  // ---- 时钟 / 复位 --------------------------------------------------------
  // 存储/计时复位（rst_n）与 cluster 的全局 pad_cpu_rst_b 同拍释放；
  // 每核 pad_core_rst_b 由 initial 序列分别释放（T0c）。
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic pad_cpu_rst_b = 1'b0;
  logic [N_HART-1:0] pad_core_rst_b = '0;
  logic [N_HART-1:0][39:0] pad_core_rvba;
  logic [N_HART-1:0] core_rst_n;
  logic [N_HART-1:0][7:0] core_hartid;
  always #(HALF_NS) clk = ~clk;

  // ---- plusargs -----------------------------------------------------------
  string  hex_path;
  longint unsigned max_cycles;
  int     trace_en;
  longint unsigned cycle_cnt;
  string  trace_path [2];

  // ---- 每 hart 的 AXI 主口 -------------------------------------------------
  // 端口按 hart 展开成 unpacked 数组，再拼给 RAM 的分组端口（下标 0 = hart0）。
  logic [1:0][3:0]    m_arid,  m_awid, m_rid, m_bid;
  logic [1:0][39:0]   m_araddr, m_awaddr;
  logic [1:0][7:0]    m_arlen, m_awlen;
  logic [1:0][2:0]    m_arsize, m_awsize;
  logic [1:0][1:0]    m_arburst, m_awburst;
  logic [1:0]         m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
  logic [1:0][127:0]  m_rdata;
  logic [1:0][3:0]    m_rresp4;
  logic [1:0][1:0]    m_rresp2, m_bresp;
  logic [1:0]         m_awvalid, m_awready;
  logic [1:0][127:0]  m_wdata;
  logic [1:0][15:0]   m_wstrb;
  logic [1:0]         m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
  // cluster 主口的 ACE-lite side-band（本 TB 存储模型不使用，仅接线/观测）
  logic [1:0]         m_arlock0, m_awlock0;
  logic [1:0][3:0]    m_arcache0, m_arsnoop0, m_awcache0, m_awsnoop0;
  logic [1:0][2:0]    m_arprot0, m_awprot0, m_awbar0;
  logic [1:0][1:0]    m_ardomain0, m_awdomain0;

  // ---- 每 hart 的中断 / 计时 / 调试 ---------------------------------------
  logic [N_HART-1:0] me_int, ms_int, mt_int, se_int, ss_int, st_int, mcip;
  logic [63:0]  mtime_q;

  // ---- 退休观测（cluster 顶层按核展开的输出）------------------------------
  logic [N_HART-1:0][5:0]        retire_valid;
  logic [N_HART-1:0][5:0][38:0]  retire_pc;
  logic [N_HART-1:0][5:0][31:0]  retire_inst;
  logic [N_HART-1:0][5:0][4:0]   retire_rd;
  logic [N_HART-1:0][5:0][63:0]  retire_wdata;
  logic [N_HART-1:0][1:0]        retire_priv;
  logic [N_HART-1:0][63:0]       instret;
  logic [N_HART-1:0][63:0]       mcause;
  logic [N_HART-1:0]             halted;
  logic [N_HART-1:0][63:0]       pmu_evt;

  // ---- 启动 / 复位观测（T0b/T0c）-----------------------------------------
  logic [N_HART-1:0][63:0] first_pc;
  logic [N_HART-1:0]       first_pc_seen;
  bit                      core0_progress_before_core1;
  longint unsigned         core1_rel_cycle;

  // ---- 共享存储 -----------------------------------------------------------
  logic [1:0]       tohost_hit, irq_req;
  logic [1:0][63:0] tohost_data;
  logic [39:0]      dbg_pa0, dbg_pa1;
  logic [63:0]      dbg_data0, dbg_data1;

  int unsigned      retired_cnt [2];
  bit               toh_seen [2];
  longint unsigned  toh_cycle [2];
  bit               done = 1'b0;
  int               trace_fd [2];

  // =========================================================================
  // 初始化
  // =========================================================================
  initial begin
    if (!$value$plusargs("hex=%s", hex_path)) begin
      $display("TB_CLUSTER: FATAL no +hex=<preloaded image>");
      $finish;
    end
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = MAX_CYC_DEF;
    if (!$value$plusargs("trace=%d", trace_en))        trace_en   = 0;

    for (int h = 0; h < N_HART; h++) begin
      retired_cnt[h] = 0;
      trace_fd[h] = 0;
      toh_seen[h] = 1'b0;
      toh_cycle[h] = 0;
      first_pc[h] = '1;
      first_pc_seen[h] = 1'b0;
    end
    me_int = '0;  ms_int = '0;
    se_int = '0;  ss_int = '0;  st_int = '0;  mcip = '0;
    // 每核 rvba（bit0=0）：核 0 = 0x8000_0000，核 1 = 0x8000_2000（不同启动地址）。
    pad_core_rvba[0] = BOOT_PC0[39:0];
    pad_core_rvba[1] = BOOT_PC1[39:0];
    mtime_q    = 64'd0;
    dbg_pa0    = 40'h0;
    dbg_pa1    = 40'h0;
    core0_progress_before_core1 = 1'b0;
    core1_rel_cycle             = 0;

    if (trace_en != 0) begin
      trace_path[0] = "cluster_hart0.trace";
      trace_path[1] = "cluster_hart1.trace";
      trace_fd[0] = $fopen(trace_path[0], "w");
      trace_fd[1] = $fopen(trace_path[1], "w");
    end

    // ---- 复位序列（手册 §5.5.1/5.5.2）------------------------------------
    // 1) 全局复位与各核复位先全部有效；
    // 2) pad_cpu_rst_b 先释放（存储/计时同拍）；
    // 3) 核 0 释放，等它真的跑起来（进度槽 0x20 非 0）；
    // 4) 再释放核 1 —— 证明独立复位：核 0 已在跑时核 1 仍被复位。
    repeat (RESET_CYCLES) @(posedge clk);
    rst_n          <= 1'b1;
    pad_cpu_rst_b  <= 1'b1;
    repeat (8) @(posedge clk);
    pad_core_rst_b[0] <= 1'b1;

    for (int i = 0; i < 20000; i++) begin
      @(posedge clk); #1;
      dbg_pa0 = 40'h20; #1;
      if (dbg_data0[31:0] != 32'd0) begin
        core0_progress_before_core1 = 1'b1;
        break;
      end
    end
    core1_rel_cycle <= cycle_cnt;
    pad_core_rst_b[1] <= 1'b1;
  end

  // 定时器中断（T25）：存储模型在程序写 0x8E0 时给单拍脉冲，这里保持 48 拍
  logic [5:0]       irq_hold;          // T25：mt_int[0] 保持拍数
  logic [63:0]      rdir_pc  [0:31];
  logic [63:0]      rdir_cyc [0:31];
  int unsigned      rdir_n = 0;
  logic             mt_int_q;          // 波形窗口触发用
  bit               wave_en;
  integer           wave_left;

  initial begin
    wave_en  = $test$plusargs("wave");
    wave_left = 0;
    if (wave_en) $dumpfile("cluster.vcd");
  end

  always @(posedge clk) begin
    if (wave_en) begin
      mt_int_q <= mt_int[0];
      if (mt_int[0] && !mt_int_q) begin
        $dumpvars(0, tb_cluster_2hart);
        wave_left <= 20000;
      end else if (wave_left > 0) begin
        wave_left <= wave_left - 1;
        if (wave_left == 1) $dumpoff;
      end
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  // =========================================================================
  // DUT：单 cluster（N_CORES=2），内部例化两个 openpif_core_top
  // =========================================================================
  openpif_cluster #(
      .N_CORES   (N_HART),
      .HART_BASE (0)
  ) u_cluster (
      .clk_i            (clk),
      .pad_cpu_rst_b    (pad_cpu_rst_b),
      .pad_core_rst_b   (pad_core_rst_b),
      .pad_core_rvba    (pad_core_rvba),
      .core_hartid_o    (core_hartid),
      .core_rst_n_o     (core_rst_n),

      // SI-B5/B6/B7 pad：默认参数下输出恒为既有常量，输入按功能模式 tie。
      .core_pad_lpmd_b           (),
      .cpu_pad_no_op             (),
      .pad_cpu_l2cache_flush_req (1'b0),
      .cpu_pad_l2cache_flush_done(),
      .pad_cpu_l2cache_init_disable(1'b0),
      .pad_core_iso_en           ({N_HART{1'b0}}),
      .pad_cpu_mdbgen            (1'b1),
      .pad_cpu_zdbgen            (16'hFFFF),
      .core_pad_zoneid           (),
      .core_pad_par_violation    (),

      .pad_core_me_int  (me_int),
      .pad_core_ms_int  (ms_int),
      .pad_core_mt_int  (mt_int),
      .pad_core_se_int  (se_int),
      .pad_core_ss_int  (ss_int),
      .pad_core_st_int  (st_int),
      .pad_core_mcip    (mcip),
      .mtime_i          (mtime_q),

      .m_arid_o         (m_arid),
      .m_araddr_o       (m_araddr),
      .m_arlen_o        (m_arlen),
      .m_arsize_o       (m_arsize),
      .m_arburst_o      (m_arburst),
      .m_arlock_o       (m_arlock0),
      .m_arcache_o      (m_arcache0),
      .m_arprot_o       (m_arprot0),
      .m_ardomain_o     (m_ardomain0),
      .m_arsnoop_o      (m_arsnoop0),
      .m_arvalid_o      (m_arvalid),
      .m_arready        (m_arready),
      .m_rid            (m_rid),
      .m_rdata          (m_rdata),
      .m_rresp          (m_rresp4),
      .m_rlast          (m_rlast),
      .m_rvalid         (m_rvalid),
      .m_rready_o       (m_rready),

      .m_awid_o         (m_awid),
      .m_awaddr_o       (m_awaddr),
      .m_awlen_o        (m_awlen),
      .m_awsize_o       (m_awsize),
      .m_awburst_o      (m_awburst),
      .m_awlock_o       (m_awlock0),
      .m_awcache_o      (m_awcache0),
      .m_awprot_o       (m_awprot0),
      .m_awbar_o        (m_awbar0),
      .m_awdomain_o     (m_awdomain0),
      .m_awsnoop_o      (m_awsnoop0),
      .m_awvalid_o      (m_awvalid),
      .m_awready        (m_awready),
      .m_wdata_o        (m_wdata),
      .m_wstrb_o        (m_wstrb),
      .m_wlast_o        (m_wlast),
      .m_wvalid_o       (m_wvalid),
      .m_wready         (m_wready),
      .m_bid            (m_bid),
      .m_bresp          (m_bresp),
      .m_bvalid         (m_bvalid),
      .m_bready_o       (m_bready),

      // ---- JTAG / 调试：本用例不启动调试，JTAG 保持空闲（tcK 常 0、trst 释放）----
      .jtag_tclk_i      (1'b0),
      .jtag_trst_n_i    (1'b1),
      .jtag_tms_i       (1'b0),
      .jtag_tdi_i       (1'b0),
      .jtag_tdo_o       (),
      .dm_ndmreset_o    (),
      .dm_hartreset_n_o (),

      .retire_valid_o   (retire_valid),
      .retire_pc_o      (retire_pc),
      .retire_inst_o    (retire_inst),
      .retire_rd_o      (retire_rd),
      .retire_wdata_o   (retire_wdata),
      .retire_priv_o    (retire_priv),
      .instret_o        (instret),
      .mcause_o         (mcause),
      .halted_o         (halted),
      .pmu_evt_pulse_o  (pmu_evt)
  );

  assign m_rresp4[0] = {2'b00, m_rresp2[0]};
  assign m_rresp4[1] = {2'b00, m_rresp2[1]};

  // =========================================================================
  // 共享存储（两个从端 → 同一份字节阵列）
  // =========================================================================
  cluster_axi_ram #(
      .PORTS(2),
      .DRAM_BYTES(16 * 1024 * 1024),
      .LOW_BYTES(64 * 1024),
      .LAT(2)
  ) u_ram (
      .clk_i        (clk),
      .rst_n        (rst_n),
      .s_arid       (m_arid),
      .s_araddr     (m_araddr),
      .s_arlen      (m_arlen),
      .s_arsize     (m_arsize),
      .s_arburst    (m_arburst),
      .s_arvalid    (m_arvalid),
      .s_arlock     (m_arlock0),
      .s_arready    (m_arready),
      .s_rid        (m_rid),
      .s_rdata      (m_rdata),
      .s_rresp      (m_rresp2),
      .s_rlast      (m_rlast),
      .s_rvalid     (m_rvalid),
      .s_rready     (m_rready),
      .s_awid       (m_awid),
      .s_awaddr     (m_awaddr),
      .s_awlen      (m_awlen),
      .s_awsize     (m_awsize),
      .s_awburst    (m_awburst),
      .s_awvalid    (m_awvalid),
      .s_awlock     (m_awlock0),
      .s_awready    (m_awready),
      .s_wdata      (m_wdata),
      .s_wstrb      (m_wstrb),
      .s_wlast      (m_wlast),
      .s_wvalid     (m_wvalid),
      .s_wready     (m_wready),
      .s_bid        (m_bid),
      .s_bresp      (m_bresp),
      .s_bvalid     (m_bvalid),
      .s_bready     (m_bready),
      .tohost_hit_o (tohost_hit),
      .irq_req_o    (irq_req),
      .tohost_data_o(tohost_data),
      .dbg_pa0      (dbg_pa0),
      .dbg_pa1      (dbg_pa1),
      .dbg_data0    (dbg_data0),
      .dbg_data1    (dbg_data1)
  );

  // =========================================================================
  // 退休观测
  // =========================================================================
  always @(posedge clk) begin
    if (!rst_n) begin
      cycle_cnt <= 0;
    end else begin
      cycle_cnt <= cycle_cnt + 1;
    end
  end

  // tohost 是单拍脉冲（RAM 侧寄存输出），必须在本拍锁存；直接判 `&tohost_hit`
  // 会与采样同拍读到旧值而永远错过后面的结束判据（实测踩过：两核 650 拍就跑完，
  // TB 却等到看门狗）。
  for (genvar h = 0; h < N_HART; h++) begin : g_toh
    always @(posedge clk) begin
      if (rst_n && tohost_hit[h] && !toh_seen[h]) begin
        toh_seen[h]  <= 1'b1;
        toh_cycle[h] <= cycle_cnt;
      end
    end
  end

  for (genvar h = 0; h < N_HART; h++) begin : g_retire
    always @(posedge clk) begin
      if (rst_n && !done) begin
        for (int l = 0; l < 6; l++) begin
          if (retire_valid[h][l]) begin
            retired_cnt[h] <= retired_cnt[h] + 1;
            if (trace_en != 0 && trace_fd[h] != 0)
              $fdisplay(trace_fd[h], "%h %h %h", retire_pc[h][l], retire_inst[h][l],
                        retire_wdata[h][l]);
          end
        end
      end
    end
  end

  for (genvar h = 0; h < N_HART; h++) begin : g_first_pc
    always @(posedge clk) begin
      if (!core_rst_n[h]) begin
        first_pc_seen[h] <= 1'b0;
        first_pc[h]      <= '1;
      end else if (!first_pc_seen[h]) begin
        logic [63:0] pick;
        logic        found;
        pick  = '1;
        found = 1'b0;
        for (int l = 0; l < 6; l++) begin
          if (retire_valid[h][l] && !found) begin
            pick  = {{25{1'b0}}, retire_pc[h][l]};
            found = 1'b1;
          end
        end
        if (found) begin
          first_pc[h]      <= pick;
          first_pc_seen[h] <= 1'b1;
        end
      end
    end
  end

  // 复位顺序检查（T0d）：时钟沿判据恒生效（不依赖仿真器 --assert 开关）。
  always @(posedge clk) begin
    if (rst_n) begin
      for (int h = 0; h < N_HART; h++) begin
        if (!pad_core_rst_b[h] && core_rst_n[h])
          $error("TB: core %0d reset released while pad_core_rst_b[%0d] is low", h, h);
        if (!pad_cpu_rst_b && core_rst_n[h])
          $error("TB: core %0d reset released while pad_cpu_rst_b is low", h);
      end
      if ($rose(core_rst_n[0]) && pad_core_rst_b[1])
        $error("TB: core0 reset released after core1 (independent reset sequence broken)");
    end
  end

  // 同一判据的 SVA 形式（VCS 默认检查；Verilator 需 --assert，run.sh 已加）。
`ifndef SYNTHESIS
  property p_core0_rst_before_core1;
    @(posedge clk) disable iff (!rst_n)
      $rose(core_rst_n[0]) |-> (pad_cpu_rst_b && !pad_core_rst_b[1]);
  endproperty
  assert property (p_core0_rst_before_core1)
    else $error("TB: core0 must be the first core released (pad_cpu_rst_b first)");

  property p_core_rst_gated_by_pads;
    @(posedge clk) disable iff (!rst_n)
      core_rst_n[1] |-> pad_core_rst_b[1];
  endproperty
  assert property (p_core_rst_gated_by_pads)
    else $error("TB: core1 reset released while pad_core_rst_b[1] is low");
`endif

  task automatic rd_mem(input logic [39:0] pa, output logic [63:0] v);
    begin
      dbg_pa0 = pa;
      #1;
      v = dbg_data0;
    end
  endtask

  task automatic report_and_finish(input bit timed_out);
    logic [63:0] w_t1_0, w_t1_1, w_t2a_flag, w_t2a_data, w_t2a_seen;
    logic [63:0] w_t2b_f1, w_t2b_f2, w_t2b_r1, w_t2b_r2, w_t2b_own;
    logic [63:0] w_line_t2b, w_amo_nc, w_amo_nc_r0, w_amo_nc_r1;
    logic [63:0] w_amo_cc_r0, w_amo_cc_r1, w_line_amo;
    logic [63:0] w_lrsc_res, w_lrsc_flag0, w_lrsc_flag1, w_lrsc_data;
    logic [63:0] w_amo_race, w_race_d0, w_race_d1;
    logic [63:0] w_lrsc_same_nc, w_lrsc_same_cc, w_lrsc_cross;
    logic [63:0] w_lrsc_fence, w_lrsc_store, w_lrsc_noop, w_lrsc_otherline;
    logic [63:0] w_lrsc_ncld, w_lrsc_branch, w_lrsc_sameld, w_lrsc_peer, w_lrsc_drain;
    logic [63:0] w_lrsc_longloop, w_lrsc_loopload;
    logic [63:0] w_life8, w_life16, w_life32, w_life200;
    logic [63:0] w_nolr, w_samest, w_evict, w_loop64, w_irqloop, w_irqcnt;
    logic [63:0] w_pr0, w_pr1;
    logic [63:0] w_mhartid0, w_mhartid1;
    int n_pass;
    begin
      if (done) return;
      done = 1'b1;

      rd_mem(40'h00,        w_t1_0);        // 占位（保持 rd_mem 时序一致）
      rd_mem(40'h20,        w_pr0);
      rd_mem(40'h30,        w_pr1);
      rd_mem(40'h40,        w_mhartid0);
      rd_mem(40'h48,        w_mhartid1);
      rd_mem(40'h100,       w_t1_0);
      rd_mem(40'h108,       w_t1_1);
      rd_mem(40'h200,       w_t2a_data);
      rd_mem(40'h208,       w_t2a_flag);
      rd_mem(40'h210,       w_t2a_seen);    // hart1 读回的 0xA5
      rd_mem(40'h300,       w_t2b_f1);
      rd_mem(40'h2F8,       w_t2b_f2);
      rd_mem(40'h310,       w_t2b_r1);
      rd_mem(40'h308,       w_t2b_r2);
      rd_mem(40'h320,       w_t2b_own);
      rd_mem(40'h400,       w_amo_nc);
      rd_mem(40'h410,       w_amo_nc_r0);
      rd_mem(40'h418,       w_amo_nc_r1);
      rd_mem(40'h420,       w_amo_cc_r0);
      rd_mem(40'h428,       w_amo_cc_r1);
      rd_mem(40'h600,       w_amo_race);
      rd_mem(40'h450,       w_race_d0);
      rd_mem(40'h448,       w_race_d1);
      rd_mem(40'h500,       w_lrsc_data);
      rd_mem(40'h708,       w_lrsc_same_nc);
      rd_mem(40'h710,       w_lrsc_same_cc);
      rd_mem(40'h730,       w_lrsc_cross);
      rd_mem(40'h738,       w_lrsc_fence);
      rd_mem(40'h748,       w_lrsc_store);
      rd_mem(40'h760,       w_lrsc_noop);
      rd_mem(40'h778,       w_lrsc_otherline);
      rd_mem(40'h780,       w_lrsc_ncld);
      rd_mem(40'h788,       w_lrsc_branch);
      rd_mem(40'h790,       w_lrsc_sameld);
      rd_mem(40'h7b0,       w_lrsc_peer);
      rd_mem(40'h7e8,       w_lrsc_drain);
      rd_mem(40'h7f0,       w_lrsc_longloop);
      rd_mem(40'h7f8,       w_lrsc_loopload);
      rd_mem(40'h810,       w_life8);
      rd_mem(40'h818,       w_life16);
      rd_mem(40'h820,       w_life32);
      rd_mem(40'h828,       w_life200);
      rd_mem(40'h830,       w_nolr);
      rd_mem(40'h838,       w_samest);
      rd_mem(40'h840,       w_evict);
      rd_mem(40'h848,       w_loop64);
      rd_mem(40'h850,       w_irqloop);
      rd_mem(40'h858,       w_irqcnt);
      rd_mem(40'h510,       w_lrsc_flag0);
      rd_mem(40'h518,       w_lrsc_flag1);
      rd_mem(40'h520,       w_lrsc_res);
      rd_mem(40'h00_8001_0200, w_line_t2b);
      rd_mem(40'h00_8001_0400, w_line_amo);

      $display("");
      $display("================ CLUSTER 2-HART FEASIBILITY ================");
      $display("cycles=%0d  retired hart0=%0d hart1=%0d  tohost(cycle) h0=%0d h1=%0d %s",
               cycle_cnt, retired_cnt[0], retired_cnt[1],
               toh_cycle[0], toh_cycle[1], timed_out ? "(TIMEOUT)" : "");
      $display("progress slots: hart0=%0d hart1=%0d   mcause: h0=%h h1=%h",
               w_pr0, w_pr1, mcause[0], mcause[1]);
      $display("");
      $display("-- T0 identity / boot / reset (SI-A1 + SI-A4) --------------");
      $display("  mhartid readback: h0=%0d (expect 0)  h1=%0d (expect 1)",
               w_mhartid0, w_mhartid1);
      $display("  first retired PC: h0=%h (expect 80000000)  h1=%h (expect 80002000)",
               first_pc[0], first_pc[1]);
      $display("  reset order: cpu-first=%0d  core0-ran-before-core1-release=%0d  core1-rel-cycle=%0d",
               core_rst_n[0] && core_rst_n[1], core0_progress_before_core1, core1_rel_cycle);
      $display("");
      $display("-- T1 no-contention shared writes (nc) ----------------------");
      $display("  nc[0x100]=%h (expect 11)   nc[0x108]=%h (expect 22)",
               w_t1_0[31:0], w_t1_1[31:0]);
      $display("");
      $display("-- T2a producer/consumer visibility over nc ----------------");
      $display("  nc[0x200]=%h  hart1 read back nc[0x210]=%h (expect a5), flag=%h",
               w_t2a_data[31:0], w_t2a_seen[31:0], w_t2a_flag[31:0]);
      $display("");
      $display("-- T2b cacheable line: private L1D/L2 -> no coherence ------");
      $display("  hart1 first read=%h (expect 0)  second read=%h (expect 0 = stale)",
               w_t2b_r1[31:0], w_t2b_r2[31:0]);
      $display("  hart0 own read=%h (expect 5a)   DRAM[0x8001_0200]=%h (expect 0: write-back, never left L1D)",
               w_t2b_own[31:0], w_line_t2b);
      $display("  flags: f1=%h f2=%h", w_t2b_f1[31:0], w_t2b_f2[31:0]);
      $display("");
      $display("-- T3a serialized AMO on nc page (two AMOs, non-overlapping) --");
      $display("  nc[0x400]=%h (0+1+1 => 2: nc 页 AMO 的 RMW 自身可用)",
               w_amo_nc[31:0]);
      $display("  old values: hart0=%h hart1=%h", w_amo_nc_r0[31:0], w_amo_nc_r1[31:0]);
      $display("");
      $display("-- T3c CONCURRENT AMO race on nc page (2 x 64 amoadd.d) ------");
      $display("  nc[0x600]=%0d (atomic => 128; <128 => lost updates)  done0=%h done1=%h",
               w_amo_race, w_race_d0[31:0], w_race_d1[31:0]);
      $display("");
      $display("-- T3b dual-core AMO on cacheable page ----------------------");
      $display("  old values: hart0=%h hart1=%h  DRAM[0x8001_0400]=%h (expect 0 = lost update)",
               w_amo_cc_r0[31:0], w_amo_cc_r1[31:0], w_line_amo);
      $display("");
      $display("-- T4 LR/SC vs foreign store --------------------------------");
      $display("  nc[0x500]=%h request flag=%h ack flag=%h  SC result=%h (0=success; ISA needs 1=fail)",
               w_lrsc_data[31:0], w_lrsc_flag0[31:0], w_lrsc_flag1[31:0], w_lrsc_res[31:0]);
      $display("-- T5/T6/T7 LR-SC monitor scope -----------------------------");
      $display("  same-hart adjacent  nc page      SC=%h (0=success)  [baseline]",
               w_lrsc_same_nc[31:0]);
      $display("  same-hart adjacent  cacheable    SC=%h (0=success)  [baseline]",
               w_lrsc_same_cc[31:0]);
      $display("  foreign store, then SC (cacheable) SC=%h (ISA: 1=fail)",
               w_lrsc_cross[31:0]);
      $display("  LR -> fence -> SC        (cacheable) SC=%h (0=fence keeps reservation)",
               w_lrsc_fence[31:0]);
      $display("  LR -> own nc store -> SC (cacheable) SC=%h (0=other-addr store keeps it)",
               w_lrsc_store[31:0]);
      $display("  LR -> peer ack only -> SC (cacheable) SC=%h (0=peer traffic alone keeps it)",
               w_lrsc_noop[31:0]);
      $display("  LR -> peer writes OTHER line -> SC  SC=%h (0=only same-granule clears)",
               w_lrsc_otherline[31:0]);
      $display("  LR -> 4x nc load -> SC (cacheable)   SC=%h (0=nc load keeps it)",
               w_lrsc_ncld[31:0]);
      $display("  LR -> short branch loop -> SC        SC=%h (0=branch keeps it)",
               w_lrsc_branch[31:0]);
      $display("  LR -> same-line load -> SC           SC=%h (0=same-line load keeps it)",
               w_lrsc_sameld[31:0]);
      $display("  LR -> peer writes line -> SC         SC=%h (1=global monitor sees peer write)",
               w_lrsc_peer[31:0]);
      $display("  LR -> other-addr store drained -> SC SC=%h (0=other-addr store keeps it)",
               w_lrsc_drain[31:0]);
      $display("  LR -> 300-cycle int loop -> SC       SC=%h (0=time alone keeps it)",
               w_lrsc_longloop[31:0]);
      $display("  LR -> 60x nc load loop -> SC         SC=%h (0=load loop keeps it)",
               w_lrsc_loopload[31:0]);
      $display("  reservation lifetime (SC after N-iteration int loop): 8=%h 16=%h 32=%h 200=%h",
               w_life8[31:0], w_life16[31:0], w_life32[31:0], w_life200[31:0]);
      $display("-- I-171 negative / lifetime / interrupt ---------------------");
      $display("  SC without LR            SC=%h (expect 1=fail)", w_nolr[31:0]);
      $display("  LR -> same-addr store -> SC  SC=%h (expect 1=fail)", w_samest[31:0]);
      $display("  LR -> evict line (10 rows) -> SC  SC=%h (expect 0=keep)", w_evict[31:0]);
      $display("  64x LR/SC retry loop     rc=%h (expect 0=all ok)", w_loop64[31:0]);
      $display("  IRQ-interrupted 64x loop rc=%h (expect 0) irq_count=%0d (expect >0)",
               w_irqloop[31:0], w_irqcnt);
      $display("============================================================");

      // ---- 判定（"可行 = 预期观测成立"）--------------------------------
      n_pass = 0;
      if (w_mhartid0[7:0] == 8'd0 && w_mhartid1[7:0] == 8'd1) n_pass++;
      else $display("CHECK FAIL T0a: mhartid readback (expect 0 / 1)");
      if (first_pc_seen[0] && first_pc_seen[1] &&
          first_pc[0] == 64'h0000_0000_8000_0000 &&
          first_pc[1] == 64'h0000_0000_8000_2000) n_pass++;
      else $display("CHECK FAIL T0b: per-core rvba boot PC (h0=%h h1=%h)",
                    first_pc[0], first_pc[1]);
      if (core0_progress_before_core1 && core1_rel_cycle != 0 &&
          core_rst_n[0] && core_rst_n[1]) n_pass++;
      else $display("CHECK FAIL T0c: independent per-core reset sequence");
      if (w_t1_0[31:0] == 32'h11 && w_t1_1[31:0] == 32'h22) n_pass++;
      else $display("CHECK FAIL T1: shared nc writes not both visible");
      if (w_t2a_flag[31:0] == 32'd1 && w_t2a_seen[31:0] == 32'hA5) n_pass++;
      else $display("CHECK FAIL T2a: nc producer/consumer handshake");
      if (w_t2b_r1[31:0] == 32'd0 && w_t2b_r2[31:0] == 32'd0 &&
          w_t2b_own[31:0] == 32'h5A && w_line_t2b[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T2b: expected stale read + dirty-in-L1D (no coherence)");

      // ---- I-170：并发 AMO ----
      if (w_amo_race == 64'd128) n_pass++;
      else $display("CHECK FAIL T3c: concurrent nc AMO lost updates (expect 128, got %0d)",
                    w_amo_race);
      // ---- I-171：LR/SC 保留语义与寿命 ----
      if (w_lrsc_same_nc[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T5: same-hart adjacent LR/SC on nc page failed");
      if (w_lrsc_same_cc[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T6: same-hart adjacent LR/SC on cacheable page failed (SC before LR completion)");
      if (w_lrsc_res[31:0] == 32'd1) n_pass++;
      else $display("CHECK FAIL T4: foreign nc store did not break the reservation (global monitor)");
      if (w_lrsc_fence[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T8: fence cleared the reservation");
      if (w_lrsc_store[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T9: unrelated nc store cleared the reservation");
      if (w_lrsc_noop[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T10: peer traffic alone cleared the reservation");
      if (w_lrsc_otherline[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T11: peer write to another line cleared the reservation");
      if (w_lrsc_ncld[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T12: nc loads cleared the reservation");
      if (w_lrsc_branch[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T13: branch loop cleared the reservation");
      if (w_lrsc_sameld[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T14: same-line load cleared the reservation");
      if (w_lrsc_longloop[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T18: long integer loop cleared the reservation");
      if (w_lrsc_loopload[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T19: nc load loop cleared the reservation");
      if (w_life8[31:0] == 0 && w_life16[31:0] == 0 &&
          w_life32[31:0] == 0 && w_life200[31:0] == 0) n_pass++;
      else $display("CHECK FAIL T20: reservation lifetime too short (8=%h 16=%h 32=%h 200=%h)",
                    w_life8[31:0], w_life16[31:0], w_life32[31:0], w_life200[31:0]);
      if (w_nolr[31:0] == 32'd1) n_pass++;
      else $display("CHECK FAIL T21: SC without LR must fail (got %h)", w_nolr[31:0]);
      if (w_samest[31:0] == 32'd1) n_pass++;
      else $display("CHECK FAIL T22: same-address store between LR/SC must fail SC (got %h)",
                    w_samest[31:0]);
      if (w_evict[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T23: cache eviction between LR/SC broke the reservation");
      if (w_loop64[31:0] == 32'd0) n_pass++;
      else $display("CHECK FAIL T24: 64x LR/SC retry loop did not complete");
      if (w_irqloop[31:0] == 32'd0 && w_irqcnt != 0) n_pass++;
      else $display("CHECK FAIL T25: IRQ-interrupted LR/SC loop (rc=%h irq=%0d)",
                    w_irqloop[31:0], w_irqcnt);

      if (timed_out) begin
        $display("RESULT cluster_2hart FAIL (timeout at %0d cycles)", cycle_cnt);
      end else if (n_pass == 25) begin
        $display("RESULT cluster_2hart PASS (%0d/25 checks)", n_pass);
      end else begin
        $display("RESULT cluster_2hart FAIL (%0d/25 checks)", n_pass);
      end

      if (trace_fd[0] != 0) $fclose(trace_fd[0]);
      if (trace_fd[1] != 0) $fclose(trace_fd[1]);
      #(HALF_NS * 2);
      $finish;
    end
  endtask

  int unsigned flush_seen;
  always_ff @(posedge clk) begin
    if (!rst_n) flush_seen <= 0;
    else if (u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.flush_valid_i &&
             cycle_cnt > 400000 && flush_seen < 40) begin
      $display("[FLUSH] cyc=%0d kind=%0d tag=%0d pc=0x%0h ret_next=0x%0h trap_epc=0x%0h intr_v=%b irq_req=%b commit_n=%0d",
               cycle_cnt,
               u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.flush_kind_i,
               u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.flush_tag_i,
               u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.flush_pc_i,
               u_cluster.g_core_inst[0].u_core.ret_next_pc,
               u_cluster.g_core_inst[0].u_core.trap_epc,
               u_cluster.g_core_inst[0].u_core.retire_intr_valid,
               irq_req[0],
               u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.commit_n);
flush_seen <= flush_seen + 1;
    end
  end
  logic wb78_d, wb78n_d;
  always_ff @(posedge clk) begin
    if (!rst_n) begin wb78_d <= 1'b0; wb78n_d <= 1'b0; end
    for (int w = 0; w < 2; w++)
      if (rst_n && u_cluster.g_core_inst[0].u_core.u_lsu.wb_valid_o[w] &&
          u_cluster.g_core_inst[0].u_core.u_lsu.wb_tag_o[w] == 8'd78) begin
        $display("[WB78] cyc=%0d lane=%0d st=%b push=%b", cycle_cnt, w,
                 u_cluster.g_core_inst[0].u_core.u_lsu.wb_is_store_o[w],
                 u_cluster.g_core_inst[0].u_core.lsu_push_v[w]);
        wb78_d <= 1'b1;
      end else if (wb78_d) begin
        $display("[WB78N] cyc=%0d head_v=%b head_tag=%0d pop=%b cnt=%0d robv5=%b comp78=%b",
                 cycle_cnt, u_cluster.g_core_inst[0].u_core.lsu_wb_head.valid,
                 u_cluster.g_core_inst[0].u_core.lsu_wb_head.rob_tag,
                 u_cluster.g_core_inst[0].u_core.lsu_fifo_pop,
                 u_cluster.g_core_inst[0].u_core.lsu_fifo_cnt_q,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.wb_valid_i[5],
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.completed_q[78]);
        wb78_d <= 1'b0;
        wb78n_d <= 1'b1;
      end else if (wb78n_d) begin
        $display("[WB78P] cyc=%0d comp78=%b disp_v=%b head_q=%0d cnt=%0d",
                 cycle_cnt, u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.completed_q[78],
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.disp_valid_i,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.head_q,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.count_q);
        wb78n_d <= 1'b0;
      end
      for (int l = 0; l < 6; l++)
        if (rst_n && u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.disp_valid_i[l] &&
            u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.disp_tag[l] == 8'd78)
          $display("[DUP78] cyc=%0d lane=%0d head=%0d cnt=%0d tailp0=%0d",
                   cycle_cnt, l,
                   u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.head_q,
                   u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.count_q,
                   u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.tail_plus_q[0]);
      if (u_cluster.g_core_inst[0].u_core.lsu_fifo_pop &&
          !u_cluster.g_core_inst[0].u_core.lsu_wb_head.valid)
        $display("[POPINV] cyc=%0d cnt=%0d head_tag=%0d", cycle_cnt,
                 u_cluster.g_core_inst[0].u_core.lsu_fifo_cnt_q,
                 u_cluster.g_core_inst[0].u_core.lsu_wb_head.rob_tag);
    if (rst_n && u_cluster.g_core_inst[0].u_core.fe_f3_redirect) begin
      rdir_pc[rdir_n[4:0]]  <= 64'(u_cluster.g_core_inst[0].u_core.fe_f3_redirect_pc);
      rdir_cyc[rdir_n[4:0]] <= cycle_cnt;
      rdir_n <= rdir_n + 1;
    end
  end

  // T25：软件写 0x8E0 触发，TB 把 hart0 的 mt_int 拉高 48 拍
  always @(posedge clk) begin
    if (!rst_n) begin
      irq_hold <= 6'd0;
      mt_int   <= '0;
    end else begin
      if (irq_req[0])      irq_hold <= 6'd48;
      else if (irq_hold != 6'd0) irq_hold <= irq_hold - 6'd1;
      mt_int[0] <= irq_req[0] || (irq_hold != 6'd0);
    end
  end

  // 两个 hart 都写了 tohost ⇒ 程序结束（正常路径）；否则看门狗超时（仍然出观测报告）
  always @(posedge clk) begin
    if (rst_n && !done) begin
      if (toh_seen[0] && toh_seen[1]) begin
        report_and_finish(1'b0);
      end else if (cycle_cnt >= max_cycles) begin
        $display("TB_CLUSTER: watchdog timeout at %0d cycles", cycle_cnt);
        $display("[DPC0] core0 dpc=%h", u_cluster.core_dbg_dpc[0]);
        $display("[T25DBG] h0 mtval=%h mcause=%h mepc=%h sepc=%h mstatus=%h satp=%h priv=%0d",
                 u_cluster.g_core_inst[0].u_core.csr_mtval,
                 u_cluster.g_core_inst[0].u_core.csr_mcause, u_cluster.g_core_inst[0].u_core.csr_mepc,
                 u_cluster.g_core_inst[0].u_core.csr_sepc, u_cluster.g_core_inst[0].u_core.csr_mstatus,
                 u_cluster.g_core_inst[0].u_core.csr_satp, u_cluster.g_core_inst[0].u_core.trap_prv);
        $display("[T25SQ] cmt_pend=%b pa=%0h cmt=%b nc=%b sc=%b fault=%b seq=%0d tag=%0d dr_nc=%b nc_gate=%b amo_busy=%b bar_pend=%b sq_bar_ok=%b dr_v=%b",
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_cmt_pend,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.pa,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.committed,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.nc,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.is_sc,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.fault,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.seq,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_entry.rob_tag,
                 u_cluster.g_core_inst[0].u_core.u_lsu.dr_nc,
                 u_cluster.g_core_inst[0].u_core.u_lsu.nc_gate,
                 u_cluster.g_core_inst[0].u_core.u_lsu.amo_busy,
                 u_cluster.g_core_inst[0].u_core.u_lsu.bar_pending_q,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_bar_ok,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_v);
        $display("[T78] head_q=%0d count_q=%0d lim=%0d completed_q=%b wb_pend_q=%b",
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.head_q,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.count_q,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.win_lim_q,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.completed_q[78],
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.wb_pend_q[78]);
        $display("[ROBHEAD] pc=0x%0h inst=0x%08h ser=%b cmpl=%b tag=%0d",
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.pw_q[0].pc,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.pw_q[0].inst,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.pw_q[0].serializing,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.pw_q[0].completed,
                 u_cluster.g_core_inst[0].u_core.u_rename_top.u_rob.pw_q[0].rob_tag);
        for (int k = 0; k < 16; k++) begin
          automatic int ii = (rdir_n + k) & 31;
          $display("[RDIR] cyc=%0d pc=0x%0h", rdir_cyc[ii], rdir_pc[ii]);
        end
        $display("[T25LSU] h0 pc=%h lq=%0d sq=%0d st_if=%b resv=%b sq_dr=%b rpl=%b",
                 u_cluster.g_core_inst[0].u_core.fe_f1_pc,
                 u_cluster.g_core_inst[0].u_core.u_lsu.lq_count,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_count,
                 u_cluster.g_core_inst[0].u_core.u_lsu.st_if_q,
                 u_cluster.g_core_inst[0].u_core.u_lsu.resv_valid,
                 u_cluster.g_core_inst[0].u_core.u_lsu.sq_dr_v,
                 u_cluster.g_core_inst[0].u_core.u_lsu.lq_rpl_v);
        for (int k = 0; k < 6; k++)
          if (retire_valid[0][k])
            $display("[PC0] pc=%h inst=%h rd=x%0d", retire_pc[0][k], retire_inst[0][k], retire_rd[0][k]);
        report_and_finish(1'b1);
      end
    end
  end

endmodule
