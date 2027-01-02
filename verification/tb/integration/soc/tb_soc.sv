// =============================================================================
// tb_soc — OPENPIF SoC 顶层三场景（hello boot / PLIC 唤醒 / 双核 rvba）
//
// 结构
//   DUT  openpif_soc（N_CORES 为 TB 参数，Verilator 用 -GN_CORES=1|2 覆盖）
//   RAM  cluster_axi_ram #(PORTS=1)：接 SoC 系统 AXI 主口，提供 DRAM / nc 低区 /
//        tohost 观测窗（与 verification/tb/integration/soc_smoke、cluster TB 同一模型）。
//
// 场景（+mode=）
//   0 hello：无中断 boot；程序写 0x1234（boot 证据）后写 1（PASS）。
//   1 plic ：配置 PLIC/CLINT → tohost=0xABCD → TB 给源 1 打脉冲 → MEIP claim/
//             complete → MTIMECMP → MTIP → tohost=1（PASS）。
//   2 dual ：N_CORES=2；核 0 rvba=0x8000_0000、核 1 rvba=0x8000_2000；核 0 先
//             释放，看到 0xA0（0xA0+mhartid0）后再释放核 1；核 1 写 0xB1
//             （0xB0+mhartid1）。两核各写 1 视为 PASS。
//
// 判据：`RESULT tb_soc PASS`；`+max_cycles=` 超时打印 mcause/halted 后 FAIL。
//
// @spec-ref spec/design/soc_integration.md §1.2 §1.6 §2.3（SI-A4）
// =============================================================================
`timescale 1ns/1ps

module tb_soc #(
    parameter int unsigned N_CORES = 1,
    // SI-B5/B6/B7 pad 使能档（默认 0 = 既有常量；mode=3 需 LPM_EN=TEE_EN=1）
    parameter bit LPM_EN = 1'b0,
    parameter bit TEE_EN = 1'b0
);
  import openpif_params_pkg::*;

  localparam int unsigned N_SRC   = 1024;
  localparam int unsigned PA_W    = 40;
  localparam int unsigned ID_W    = 4;
  localparam int unsigned HALF_NS = 5;
  localparam int unsigned RESET_CYCLES = 16;
  localparam logic [31:0]  PLIC_BASE  = 32'h0C00_0000;
  localparam logic [31:0]  CLINT_BASE = 32'h0200_0000;

  // ---- 时钟 / 复位 / strap ------------------------------------------------
  logic clk = 1'b0;
  always #(HALF_NS) clk = ~clk;

  logic                     pad_cpu_rst_b = 1'b0;
  logic [N_CORES-1:0]       pad_core_rst_b = '0;
  logic [N_CORES-1:0][39:0] pad_core_rvba = '0;
  logic [N_CORES-1:0][7:0]  pad_core_hartid = '0;

  // ---- 场景状态（先声明：复位序列要等 core0_id_seen）---------------------
  string  hex_path;
  int     mode;
  longint unsigned max_cycles = 400_000;
  longint unsigned cyc = 0;

  logic src1_r, src_sent;
  logic boot_seen, armed_seen, pass_seen, fail_seen;
  logic core0_id_seen, core1_id_seen;
  int   pass_cnt;
  // retire trace 观测（REQ-OBS-01 的两档证据）：
  //   OBS_TRACE_EN=1 → 至少出现一次非零退休；=0 → trace 端口必须恒 0。
  logic obs_trace_seen, obs_trace_bad;

  // 复位后释放（双核时核 1 等核 0 的首个 tohost 观测）
  initial begin
    repeat (RESET_CYCLES) @(posedge clk);
    pad_cpu_rst_b     <= 1'b1;
    pad_core_rst_b[0] <= 1'b1;
    for (int i = 1; i < N_CORES; i++) begin
      wait (core0_id_seen);
      pad_core_rst_b[i] <= 1'b1;
    end
  end

  // rvba / hartid strap：核 0 0x8000_0000，核 1 0x8000_2000；hartid = 序号。
  always_comb begin
    pad_core_rvba   = '0;
    pad_core_hartid = '0;
    for (int c = 0; c < N_CORES; c++)
      pad_core_rvba[c] = 40'h00_8000_0000 + 40'(c) * 40'h2000;
    for (int c = 0; c < N_CORES; c++) pad_core_hartid[c] = 8'(c);
  end

  // ---- 系统 AXI 主口（SoC ↔ RAM）----------------------------------------
  logic [ID_W-1:0]  m_arid, m_rid, m_awid, m_bid;
  logic [PA_W-1:0]  m_araddr, m_awaddr;
  logic [7:0]       m_arlen, m_awlen;
  logic [2:0]       m_arsize, m_awsize;
  logic [1:0]       m_arburst, m_awburst, m_ardomain, m_awdomain;
  logic [3:0]       m_arcache, m_arsnoop, m_awcache, m_awsnoop, m_rresp;
  logic [2:0]       m_arprot, m_awprot, m_awbar;
  logic             m_arlock, m_awlock;
  logic             m_arvalid, m_arready, m_awvalid, m_awready;
  logic [127:0]     m_rdata, m_wdata;
  logic [15:0]      m_wstrb;
  logic             m_rlast, m_rvalid, m_rready;
  logic             m_wlast, m_wvalid, m_wready;
  logic [1:0]       m_bresp, ram_rresp;
  logic             m_bvalid, m_bready;

  // RAM 从口 RRESP 是 2 bit；ACE-lite 主口是 4 bit（高位补 0）。
  assign m_rresp = {2'b00, ram_rresp};

  // ---- SoC 输入：中断 / 计时 / DFT / JTAG --------------------------------
  logic [N_SRC-1:0] irq_src;
  logic [N_SRC-1:0] irq_src_pulse;
  logic [63:0]      sys_cnt_q;

  logic [N_CORES-1:0][7:0]  core_hartid;
  logic [N_CORES-1:0]       core_rst_n;
  logic [N_CORES-1:0][5:0]  core_ret_valid;
  logic [N_CORES-1:0][5:0][38:0] core_ret_pc;
  logic [N_CORES-1:0][5:0][31:0] core_ret_inst;
  logic [N_CORES-1:0]       core_halted;
  logic [N_CORES-1:0][63:0] core_instret, core_mcause;

  // ---- SI-B5/B6/B7 pad 观测 / 驱动 ---------------------------------------
  logic [N_CORES-1:0][1:0]  core_lpmd_b;
  logic                     cpu_no_op;
  logic                     flush_req_r;
  logic                     cpu_flush_done;
  logic [N_CORES-1:0][3:0]  core_zoneid;
  logic [N_CORES-1:0][4:0]  core_par_violation;
  int                       lpm_stage;
  logic                     lpm_sleep1_seen, lpm_sleep2_seen, flush_done_seen;
  logic                     flush_fall_seen, zone_seen;

  // ---- tohost 观测（RAM 单口）--------------------------------------------
  logic [0:0]       toh_hit;
  logic [0:0][63:0] toh_data;

  // 源 1 是 PLIC 的脉冲源（L2 ECC 预留位；本 TB 用它做 MEIP 冒烟）。
  assign irq_src_pulse = {{(N_SRC-2){1'b0}}, 2'b10};

  always_ff @(posedge clk or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) sys_cnt_q <= 64'd0;
    else                sys_cnt_q <= sys_cnt_q + 64'd1;
  end

  // ===========================================================================
  // DUT
  // ===========================================================================
  openpif_soc #(
    .N_CORES    (N_CORES),
    .HART_BASE  (0),
    .N_SRC      (N_SRC),
    .PLIC_BASE  (PLIC_BASE),
    .CLINT_BASE (CLINT_BASE),
    .LPM_EN     (LPM_EN),
    .TEE_EN     (TEE_EN)
  ) dut (
    .pll_cpu_clk    (clk),
    .pad_cpu_rst_b  (pad_cpu_rst_b),
    .pad_core_rst_b (pad_core_rst_b),
    .pad_core_rvba  (pad_core_rvba),
    .pad_core_hartid(pad_core_hartid),
    .pad_cpu_sys_cnt(sys_cnt_q),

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

    // SI-B5/B6/B7 pad：默认 LPM_EN=TEE_EN=0 ⇒ 输出为既有常量，输入按功能模式 tie。
    .core_pad_lpmd_b              (core_lpmd_b),
    .cpu_pad_no_op                (cpu_no_op),
    .pad_cpu_l2cache_flush_req    (flush_req_r),
    .cpu_pad_l2cache_flush_done   (cpu_flush_done),
    .pad_core_iso_en              ({N_CORES{1'b0}}),
    .pad_cpu_mdbgen               (1'b1),
    .pad_cpu_zdbgen               (16'hFFFF),
    .core_pad_zoneid              (core_zoneid),
    .core_pad_par_violation       (core_par_violation),

    .pad_tdt_dtm_tclk  (1'b0),
    .pad_tdt_dtm_trst_b(1'b1),
    .pad_tdt_dtm_tms   (1'b0),
    .pad_tdt_dtm_tdi   (1'b0),
    .pad_tdt_dtm_tdo   (),
    .pad_tdt_dtm_tdo_en(),
    .tdt_dm_pad_ndmreset_n (),
    .tdt_dm_pad_hartreset_n(),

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

    .core_hartid_o        (core_hartid),
    .core_rst_n_o         (core_rst_n),
    .core_pad_retire_valid(core_ret_valid),
    .core_pad_retire_pc   (core_ret_pc),
    .core_pad_retire_inst (core_ret_inst),
    .core_pad_halted      (core_halted),
    .core_instret_o       (core_instret),
    .core_mcause_o        (core_mcause)
  );

  // ===========================================================================
  // 平台 RAM
  // ===========================================================================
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
    .dbg_pa0 (40'd0), .dbg_pa1 (40'd0),
    .dbg_data0 (), .dbg_data1 ()
  );

  // ===========================================================================
  // 场景监视 / 判据
  // ===========================================================================
  always_ff @(posedge clk or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) begin
      cyc           <= 0;
      src1_r        <= 1'b0;
      src_sent      <= 1'b0;
      boot_seen     <= 1'b0;
      armed_seen    <= 1'b0;
      pass_seen     <= 1'b0;
      fail_seen     <= 1'b0;
      core0_id_seen <= 1'b0;
      core1_id_seen <= 1'b0;
      pass_cnt      <= 0;
      obs_trace_seen <= 1'b0;
      obs_trace_bad  <= 1'b0;
      flush_req_r    <= 1'b0;
      lpm_stage      <= 0;
      lpm_sleep1_seen <= 1'b0;
      lpm_sleep2_seen <= 1'b0;
      flush_done_seen <= 1'b0;
      flush_fall_seen <= 1'b0;
      zone_seen       <= 1'b0;
    end else begin
      cyc    <= cyc + 1;
      src1_r <= 1'b0;

      if (toh_hit[0]) begin
        $display("SOC_TOHOST mode=%0d value=0x%08x t=%0t",
                 mode, toh_data[0][31:0], $time);
        case (toh_data[0][31:0])
          32'h0000_1234: begin
            boot_seen <= 1'b1;
            // mode 3：mzoneid=5 写入后返回 0x1234（TEE zoneid 直通证据）
            if (mode == 3) begin
              $display("LPM: tohost 0x1234 with zoneid=%0d", core_zoneid[0]);
              if (core_zoneid[0] == 4'h5) zone_seen <= 1'b1;
            end
          end
          32'h0000_ABCD: armed_seen    <= 1'b1;
          32'h0000_00A0: core0_id_seen <= 1'b1;
          32'h0000_00B1: core1_id_seen <= 1'b1;
          32'h0000_0001: begin
            pass_seen <= 1'b1;
            pass_cnt  <= pass_cnt + 1;
          end
          32'h0000_DEAD: fail_seen <= 1'b1;
          default: ;
        endcase
      end

      // retire trace 门控检查（cluster 层 OBS_TRACE_EN）
      if (core_ret_valid != '0) begin
        if (OBS_TRACE_EN) obs_trace_seen <= 1'b1;
        else              obs_trace_bad  <= 1'b1;
      end
      if (!OBS_TRACE_EN &&
          ((core_ret_pc != '0) || (core_ret_inst != '0))) begin
        obs_trace_bad <= 1'b1;
      end

      // PLIC 源 1：配置完成后打一个单拍脉冲（脉冲源，PLIC 内部锁存边沿）
      if ((mode == 1) && armed_seen && !src_sent) begin
        src_sent <= 1'b1;
        src1_r   <= 1'b1;
      end

      // ---- mode 3：WFI → lpmd=00；唤醒 → 11；flush 握手；zoneid -----------
      if (mode == 3) begin
        case (lpm_stage)
          0: if (armed_seen) lpm_stage <= 1;
          1: if (core_lpmd_b[0] == 2'b00) begin
               $display("LPM: sleep entry seen (lpmd=%b t=%0t)", core_lpmd_b[0], $time);
               lpm_sleep1_seen <= 1'b1;
               lpm_stage       <= 2;         // 唤醒由 CLINT 定时器完成
             end
          2: if (zone_seen) lpm_stage <= 3;
          3: if (core_lpmd_b[0] == 2'b00) begin   // 再次 WFI 睡眠
               $display("LPM: sleep2 seen t=%0t", $time);
               lpm_sleep2_seen <= 1'b1;
               flush_req_r     <= 1'b1;      // SI-B6 flush 请求
               lpm_stage       <= 4;
             end
          4: if (cpu_flush_done) begin
               $display("LPM: flush done seen (no_op=%b t=%0t)", cpu_no_op, $time);
               flush_done_seen <= 1'b1;
               flush_req_r     <= 1'b0;      // 收到 done 后拉低 req
               lpm_stage       <= 5;
             end
          5: begin
               flush_fall_seen <= (cpu_flush_done === 1'b0);
               lpm_stage       <= 6;         // 第二次唤醒由 CLINT 定时器完成
             end
          default: ;
        endcase
      end
    end
  end

`ifndef SYNTHESIS
  int lpm_stage_d;
  always_ff @(posedge clk or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) lpm_stage_d <= 0;
    else if (mode == 3 && lpm_stage_d != lpm_stage) begin
      $display("LPM: stage %0d -> %0d (lpmd=%b done=%b t=%0t)", lpm_stage_d,
               lpm_stage, core_lpmd_b[0], cpu_flush_done, $time);
      lpm_stage_d <= lpm_stage;
    end
  end
`endif

  assign irq_src = {{(N_SRC-2){1'b0}}, src1_r, 1'b0};

  initial begin
    if (!$value$plusargs("hex=%s", hex_path)) begin
      $display("TB_SOC: FATAL no +hex=<image>");
      $finish;
    end
    if (!$value$plusargs("mode=%d", mode)) mode = 0;
    if ($value$plusargs("max_cycles=%d", max_cycles)) begin end

    wait (fail_seen ||
          ((mode == 0) && boot_seen && pass_seen) ||
          ((mode == 1) && pass_seen) ||
          ((mode == 2) && core0_id_seen && core1_id_seen && (pass_cnt >= 2)) ||
          ((mode == 3) && pass_seen) ||
          (cyc > max_cycles));

    repeat (4) @(posedge clk);
    if (fail_seen) begin
      $display("RESULT tb_soc FAIL (program signalled 0xDEAD, mcause0=0x%h)",
               core_mcause[0]);
    end else if (cyc > max_cycles) begin
      $display("SOC: TIMEOUT after %0d cycles (mode=%0d, mcause0=0x%h, halted=%b)",
               cyc, mode, core_mcause[0], core_halted);
      $display("RESULT tb_soc FAIL timeout");
    end else if ((mode == 3) &&
                 !(lpm_sleep1_seen && lpm_sleep2_seen && flush_done_seen &&
                   flush_fall_seen && zone_seen)) begin
      $display("SOC: LPM/TEE check failed (sleep1=%b sleep2=%b done=%b fall=%b zone=%b)",
               lpm_sleep1_seen, lpm_sleep2_seen, flush_done_seen,
               flush_fall_seen, zone_seen);
      $display("RESULT tb_soc FAIL lpm_tee");
    end else if ((mode == 0) &&
                 (OBS_TRACE_EN ? !obs_trace_seen : obs_trace_bad)) begin
      $display("SOC: OBS_TRACE check failed (en=%0d seen=%b bad=%b)",
               OBS_TRACE_EN, obs_trace_seen, obs_trace_bad);
      $display("RESULT tb_soc FAIL obs_trace");
    end else begin
      $display("SOC: PASS mode=%0d boot=%b armed=%b ids=%b/%b pass_cnt=%0d",
               mode, boot_seen, armed_seen, core0_id_seen, core1_id_seen,
               pass_cnt);
      $display("SOC: OBS_TRACE en=%0d seen=%b bad=%b",
               OBS_TRACE_EN, obs_trace_seen, obs_trace_bad);
      if (mode == 3)
        $display("SOC: LPM/TEE lpmd=%b no_op=%b done=%b zoneid=%0d par=%b",
                 core_lpmd_b[0], cpu_no_op, cpu_flush_done,
                 core_zoneid[0], core_par_violation[0]);
      $display("RESULT tb_soc PASS");
    end
    $finish;
  end

endmodule
