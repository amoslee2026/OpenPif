// =============================================================================
// 文件: rtl/soc/openpif_soc.sv
// 模块: openpif_soc — OPENPIF SoC 顶层（cluster + PIC + 地址译码 + pad 层 tie-off）
//
// 层次
//   openpif_cluster (N_CORES 个 openpif_core_top)
//     └─ 每核 AXI4 主口 → openpif_soc_fabric
//          ├─ 每核 openpif_soc_port：PLIC/CLINT 窗口 → PIC，其余 → 系统主口
//          ├─ openpif_soc_axim_merge ×2（系统 128 bit / PIC 32 bit）
//          └─ openpif_pic_top（PLIC + CLINT，AXI4 从口）
//
// 地址窗口（参数，缺省 = 本仓 sysmap 复位地图）
//   PLIC  0x0C00_0000 + 4 MB；CLINT 0x0200_0000 + 64 KB，经 NC 路径命中 PIC。
//
// 顶层端口口径（SI-A4）
//   命名按集成手册（`pad_*` / `core*_pad_*` / `tdt_dm_pad_*`）；内部端口仍用
//   本仓 `*_i/*_o` 语义。调试子系统由 cluster 内部的 `openpif_dbg_top`
//   （DTM/TAP → DMI CDC → DM）实现，本层只把 5 线 JTAG pad 透传下去，并把
//   DM 的 `ndmreset` / `hartreset` 接到 pad 与复位分发（`DEBUG_EN=0` 时两者
//   保持无效电平，与本层未集成调试前逐位等价）。
//
// 未用输入 tie-off 表（功能模式；pad ring 侧接对应常值）
//   pad_yy_scan_enable / _icg_scan_en / _dft_clk_rst_b / _dft_clk_disable /
//   _dft_ram_hold / _dft_mcp_hold / _dft_clk_sel / _mbist_mode / _mbist_req /
//   _mbist_rst_b / pad_tdt_icg_scan_en            → 0（DFT/MBIST 本波不实现）
//   pad_cpu_l2cache_init_disable                 → 0（L2 无该端口，SI-B6 落点）
//   pad_tdt_dtm_tclk/_trst_b/_tms/_tdi           → 接 cluster 的 JTAG 输入（DEBUG_EN=1）；
//                                                 DEBUG_EN=0 时 cluster 不消费（tie 表落点）
//   DCP `pad_slvif_*` / LLP `pad_llp_*` 输入     → 0（core 无对应端口，不引出）
//   pad_core(x)_hartid                            → HART_BASE+x（strap 校验，SVA）
//   pad_yy_scan_mode / pad_yy_scan_rst_b           → 复位同步器 scan 旁路（使用）
//
// @spec-ref spec/design/soc_integration.md §1.2 §1.6 §1.8（SI-A4）
// @spec-ref spec/design/microarch/system.md §10（复位向量）
module openpif_soc
  import openpif_params_pkg::*;
#(
    parameter int unsigned N_CORES    = 1,
    parameter int unsigned HART_BASE  = 0,
    parameter int unsigned N_SRC      = 1024,
    parameter logic [31:0] PLIC_BASE  = 32'h0C00_0000,
    parameter logic [31:0] CLINT_BASE = 32'h0200_0000,
    parameter int unsigned PLIC_SIZE  = 4 * 1024 * 1024,
    parameter int unsigned CLINT_SIZE = 64 * 1024,
    // SI-B5/B6 padding 层开关；默认 0 = 端口存在但输出保持既有常量。
    parameter bit LPM_EN = 1'b0,
    // SI-B7 TEE pad 开关；默认 0 = 全放行（mdbgen=1、zdbgen=全 1）。
    parameter bit TEE_EN = 1'b0,
    // 调试子系统总开关（透传 cluster）：1（默认）= JTAG/DM 接入；
    // 0 = JTAG 输入不消费、TDO/ndmreset/hartreset 保持无效电平（既有行为）。
    parameter bit DEBUG_EN = 1'b1,
    // 加入调试组的 hart 数（1..N_CORES，缺省 1 = 单 hart 拓扑，见 cluster 同名参数）。
    parameter int unsigned DBG_HARTS = 1,
    // ---- 安全接入段（默认全关；对应参数 0 时数据面逐位不变）----------------
    // IOPMP：系统主口 master 侧过滤；配置窗口 4 KiB @IOPMP_BASE
    parameter bit          IOPMP_EN       = 1'b0,
    parameter logic [31:0] IOPMP_BASE     = 32'h0D00_0000,
    parameter int unsigned IOPMP_SRC_ID   = 0,
    // IOPMP 违规中断的 PLIC 源号（源 1 预留给 L2 ECC）
    parameter int unsigned IOPMP_PLIC_SRC = 2,
    // Zone 属性插入 + TEE 总线鉴权；配置窗口 4 KiB @TEE_CFG_BASE
    parameter bit          ZONE_EN        = 1'b0,
    parameter logic [31:0] TEE_CFG_BASE   = 32'h0D00_1000,
    // PIC TEE 扩展（安全中断分组 + 篡改指示）
    parameter bit          TEE_EXT        = 1'b0
) (
    // ---- 时钟 / 复位 / status strap（手册 §4.3）---------------------------
    input  logic                              pll_cpu_clk,
    input  logic                              pad_cpu_rst_b,
    input  logic [N_CORES-1:0]                pad_core_rst_b,
    input  logic [N_CORES-1:0][39:0]          pad_core_rvba,
    input  logic [N_CORES-1:0][7:0]           pad_core_hartid,
    input  logic [63:0]                       pad_cpu_sys_cnt,

    // ---- DFT（手册表 10.1；本波除 scan 复位旁路外均为 tie）---------------
    input  logic                              pad_yy_scan_enable,
    input  logic                              pad_yy_scan_mode,
    input  logic                              pad_yy_icg_scan_en,
    input  logic                              pad_yy_scan_rst_b,
    input  logic                              pad_yy_dft_clk_rst_b,
    input  logic                              pad_yy_dft_clk_disable,
    input  logic                              pad_yy_dft_ram_hold,
    input  logic                              pad_yy_dft_mcp_hold,
    input  logic                              pad_yy_dft_clk_sel,
    input  logic                              pad_yy_mbist_mode,
    input  logic                              pad_yy_mbist_req,
    input  logic                              pad_yy_mbist_rst_b,
    input  logic                              pad_tdt_icg_scan_en,
    input  logic                              pad_cpu_l2cache_init_disable,

    // ---- JTAG / DM pad（DEBUG_EN=1 时接 cluster 内 DTM/DM）------------------
    input  logic                              pad_tdt_dtm_tclk,
    input  logic                              pad_tdt_dtm_trst_b,
    input  logic                              pad_tdt_dtm_tms,
    input  logic                              pad_tdt_dtm_tdi,
    output logic                              pad_tdt_dtm_tdo,
    // TDO 输出使能：TDO 是专用调试脚，调试子系统接入时恒 1（不与其他功能复用）。
    output logic                              pad_tdt_dtm_tdo_en,
    // DM 复位控制（手册 §13.3）：ndmreset 低有效；hartreset 逐核低有效。
    output logic                              tdt_dm_pad_ndmreset_n,
    output logic [N_CORES-1:0]                tdt_dm_pad_hartreset_n,

    // ---- 中断源（PLIC src_i；未用位接 0；源 1 预留给 L2 ECC，SI-B10）------
    input  logic [N_SRC-1:0]                  irq_src_i,
    input  logic [N_SRC-1:0]                  irq_src_pulse_i,

    // ---- 系统 AXI4 主口（128 bit；接 RAM/互连）----------------------------
    output logic [BUS_ID_W-1:0]               m_arid,
    output logic [PA_W-1:0]                   m_araddr,
    output logic [7:0]                        m_arlen,
    output logic [2:0]                        m_arsize,
    output logic [1:0]                        m_arburst,
    output logic                              m_arlock,
    output logic [3:0]                        m_arcache,
    output logic [2:0]                        m_arprot,
    output logic [1:0]                        m_ardomain,
    output logic [3:0]                        m_arsnoop,
    output logic                              m_arvalid,
    input  logic                              m_arready,
    input  logic [BUS_ID_W-1:0]               m_rid,
    input  logic [127:0]                      m_rdata,
    input  logic [3:0]                        m_rresp,
    input  logic                              m_rlast,
    input  logic                              m_rvalid,
    output logic                              m_rready,

    output logic [BUS_ID_W-1:0]               m_awid,
    output logic [PA_W-1:0]                   m_awaddr,
    output logic [7:0]                        m_awlen,
    output logic [2:0]                        m_awsize,
    output logic [1:0]                        m_awburst,
    output logic                              m_awlock,
    output logic [3:0]                        m_awcache,
    output logic [2:0]                        m_awprot,
    output logic [2:0]                        m_awbar,
    output logic [1:0]                        m_awdomain,
    output logic [3:0]                        m_awsnoop,
    output logic                              m_awvalid,
    input  logic                              m_awready,
    output logic [127:0]                      m_wdata,
    output logic [15:0]                       m_wstrb,
    output logic                              m_wlast,
    output logic                              m_wvalid,
    input  logic                              m_wready,
    input  logic [BUS_ID_W-1:0]               m_bid,
    input  logic [1:0]                        m_bresp,
    input  logic                              m_bvalid,
    output logic                              m_bready,

    // ---- 观测（手册 §4.12：6 lane superset + 本仓 instret/mcause/halted）--
    output logic [N_CORES-1:0][HART_ID_W-1:0] core_hartid_o,
    output logic [N_CORES-1:0]                core_rst_n_o,
    output logic [N_CORES-1:0][5:0]           core_pad_retire_valid,
    output logic [N_CORES-1:0][5:0][VA_W-1:0] core_pad_retire_pc,
    output logic [N_CORES-1:0][5:0][31:0]     core_pad_retire_inst,
    output logic [N_CORES-1:0]                core_pad_halted,
    output logic [N_CORES-1:0][63:0]          core_instret_o,
    output logic [N_CORES-1:0][63:0]          core_mcause_o,

    // ---- 低功耗 pad（集 表 4.9 p46；SI-B5/B6）------------------------------
    output logic [N_CORES-1:0][1:0]           core_pad_lpmd_b,
    output logic                              cpu_pad_no_op,
    input  logic                              pad_cpu_l2cache_flush_req,
    output logic                              cpu_pad_l2cache_flush_done,
    input  logic [N_CORES-1:0]                pad_core_iso_en,
    // ---- TEE pad（集 表 4.10 p46；SI-B7）-----------------------------------
    input  logic                              pad_cpu_mdbgen,
    input  logic [15:0]                       pad_cpu_zdbgen,
    output logic [N_CORES-1:0][3:0]           core_pad_zoneid,
    output logic [N_CORES-1:0][4:0]           core_pad_par_violation
);

  // ===========================================================================
  // 复位同步：pad_cpu_rst_b 异步置位 → 2 级同步释放；scan 模式直通 scan_rst_b
  //   fabric/PIC 与之同域；cluster 内部另有自己的 2 级链（SI-A1），先全局后逐核。
  //   DM 的 `dmcontrol.ndmreset`（高有效）叠加到这里：复位除 DM 外的整个系统。
  // ===========================================================================
  logic soc_rst_n;
  logic dbg_ndmreset;             // cluster 内 DM 的 ndmreset（高有效）
  logic [N_CORES-1:0] dbg_hartreset_n;   // DM hartreset（逐核低有效，直出 pad）
  logic dbg_tdo;                  // cluster 内 DTM 的 TDO
  // SoC 对外主口的 Zone 属性（fabric 直通，便于集成侧观测/接互连）
  logic [3:0] m_arzoneid, m_awzoneid;

  openpif_rst_sync #(
    .STAGES      (2),
    .ACTIVE_LOW  (1'b1),
    .SCAN_BYPASS (1'b1)
  ) u_soc_rst_sync (
    .clk_i       (pll_cpu_clk),
    .rst_async_i (pad_cpu_rst_b & ~dbg_ndmreset),
    .scan_mode_i (pad_yy_scan_mode),
    .scan_rst_b_i(pad_yy_scan_rst_b),
    .rst_sync_o  (soc_rst_n)
  );

  // ===========================================================================
  // TEE 复位控制器：PIC 篡改指示 / Zone 鉴权粘滞违规 → 系统保持在复位
  //   * 只有 pad 复位（pad_cpu_rst_b）能清粘滞；这是「检测到篡改后停机」的安全
  //     策略（不自动恢复，需外部重新上电/复位）；
  //   * TEE_EXT=0 且 ZONE_EN=0 时两路输入恒 0 ⇒ 本控制器对既有时序无影响。
  // ===========================================================================
  logic par_violation;            // 来自 fabric（PIC TEE_EXT）
  logic tee_viol;                 // 来自 fabric（Zone 鉴权）
  logic iopmp_irq;                // IOPMP 违规中断（已在 fabric 内接 PIC 源）

  logic tee_tamper_q;
  always_ff @(posedge pll_cpu_clk or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) tee_tamper_q <= 1'b0;
    else if (par_violation || tee_viol) tee_tamper_q <= 1'b1;
  end

  logic sys_cluster_rst_b;        // 叠加篡改后的 cluster 复位
  logic sys_fabric_rst_n;         // 叠加篡改后的 fabric/PIC 复位
  assign sys_cluster_rst_b = pad_cpu_rst_b & ~tee_tamper_q;
  assign sys_fabric_rst_n  = soc_rst_n & ~tee_tamper_q;

  // ===========================================================================
  // cluster：每核 AXI 主口 / 中断 / 复位
  // ===========================================================================
  logic [N_CORES-1:0][BUS_ID_W-1:0]  cm_arid;
  logic [N_CORES-1:0][PA_W-1:0]      cm_araddr;
  logic [N_CORES-1:0][7:0]           cm_arlen;
  logic [N_CORES-1:0][2:0]           cm_arsize;
  logic [N_CORES-1:0][1:0]           cm_arburst;
  logic [N_CORES-1:0]                cm_arlock;
  logic [N_CORES-1:0][3:0]           cm_arcache;
  logic [N_CORES-1:0][2:0]           cm_arprot;
  logic [N_CORES-1:0][1:0]           cm_ardomain;
  logic [N_CORES-1:0][3:0]           cm_arsnoop;
  logic [N_CORES-1:0]                cm_arvalid;
  logic [N_CORES-1:0]                cm_arready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  cm_rid;
  logic [N_CORES-1:0][127:0]         cm_rdata;
  logic [N_CORES-1:0][3:0]           cm_rresp;
  logic [N_CORES-1:0]                cm_rlast;
  logic [N_CORES-1:0]                cm_rvalid;
  logic [N_CORES-1:0]                cm_rready;

  logic [N_CORES-1:0][BUS_ID_W-1:0]  cm_awid;
  logic [N_CORES-1:0][PA_W-1:0]      cm_awaddr;
  logic [N_CORES-1:0][7:0]           cm_awlen;
  logic [N_CORES-1:0][2:0]           cm_awsize;
  logic [N_CORES-1:0][1:0]           cm_awburst;
  logic [N_CORES-1:0]                cm_awlock;
  logic [N_CORES-1:0][3:0]           cm_awcache;
  logic [N_CORES-1:0][2:0]           cm_awprot;
  logic [N_CORES-1:0][2:0]           cm_awbar;
  logic [N_CORES-1:0][1:0]           cm_awdomain;
  logic [N_CORES-1:0][3:0]           cm_awsnoop;
  logic [N_CORES-1:0]                cm_awvalid;
  logic [N_CORES-1:0]                cm_awready;
  logic [N_CORES-1:0][127:0]         cm_wdata;
  logic [N_CORES-1:0][15:0]          cm_wstrb;
  logic [N_CORES-1:0]                cm_wlast;
  logic [N_CORES-1:0]                cm_wvalid;
  logic [N_CORES-1:0]                cm_wready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  cm_bid;
  logic [N_CORES-1:0][1:0]           cm_bresp;
  logic [N_CORES-1:0]                cm_bvalid;
  logic [N_CORES-1:0]                cm_bready;

  logic [N_CORES-1:0]                core_me_int;
  logic [N_CORES-1:0]                core_ms_int;
  logic [N_CORES-1:0]                core_mt_int;
  logic [N_CORES-1:0]                core_se_int;
  logic [N_CORES-1:0]                core_ss_int;
  logic [N_CORES-1:0]                core_st_int;
  logic [6*N_CORES-1:0]              pic_irq;

  openpif_cluster #(
    .N_CORES   (N_CORES),
    .HART_BASE (HART_BASE),
    .LPM_EN    (LPM_EN),
    .TEE_EN    (TEE_EN),
    .DEBUG_EN  (DEBUG_EN),
    .DBG_HARTS (DBG_HARTS)
) u_cluster (
    .clk_i            (pll_cpu_clk),
    .pad_cpu_rst_b    (sys_cluster_rst_b),
    .pad_core_rst_b   (pad_core_rst_b),

    .pad_core_rvba    (pad_core_rvba),
    .core_hartid_o    (core_hartid_o),
    .core_rst_n_o     (core_rst_n_o),

    .core_pad_lpmd_b          (core_pad_lpmd_b),
    .cpu_pad_no_op            (cpu_pad_no_op),
    .pad_cpu_l2cache_flush_req(pad_cpu_l2cache_flush_req),
    .cpu_pad_l2cache_flush_done(cpu_pad_l2cache_flush_done),
    .pad_cpu_l2cache_init_disable(pad_cpu_l2cache_init_disable),
    .pad_core_iso_en          (pad_core_iso_en),
    .pad_cpu_mdbgen           (pad_cpu_mdbgen),
    .pad_cpu_zdbgen           (pad_cpu_zdbgen),
    .core_pad_zoneid          (core_pad_zoneid),
    .core_pad_par_violation   (core_pad_par_violation),

    // ---- JTAG / 调试（cluster 内 openpif_dbg_top）------------------------
    .jtag_tclk_i      (pad_tdt_dtm_tclk),
    .jtag_trst_n_i    (pad_tdt_dtm_trst_b),
    .jtag_tms_i       (pad_tdt_dtm_tms),
    .jtag_tdi_i       (pad_tdt_dtm_tdi),
    .jtag_tdo_o       (dbg_tdo),
    .dm_ndmreset_o    (dbg_ndmreset),
    // hartreset 逐核低有效：cluster 内已按 DBG_HARTS 屏蔽。
    .dm_hartreset_n_o (dbg_hartreset_n),

    .pad_core_me_int  (core_me_int),
    .pad_core_ms_int  (core_ms_int),
    .pad_core_mt_int  (core_mt_int),
    .pad_core_se_int  (core_se_int),
    .pad_core_ss_int  (core_ss_int),
    .pad_core_st_int  (core_st_int),
    .pad_core_mcip    ({N_CORES{1'b0}}),
    .mtime_i          (pad_cpu_sys_cnt),

    .m_arid_o         (cm_arid),
    .m_araddr_o       (cm_araddr),
    .m_arlen_o        (cm_arlen),
    .m_arsize_o       (cm_arsize),
    .m_arburst_o      (cm_arburst),
    .m_arlock_o       (cm_arlock),
    .m_arcache_o      (cm_arcache),
    .m_arprot_o       (cm_arprot),
    .m_ardomain_o     (cm_ardomain),
    .m_arsnoop_o      (cm_arsnoop),
    .m_arvalid_o      (cm_arvalid),
    .m_arready        (cm_arready),
    .m_rid            (cm_rid),
    .m_rdata          (cm_rdata),
    .m_rresp          (cm_rresp),
    .m_rlast          (cm_rlast),
    .m_rvalid         (cm_rvalid),
    .m_rready_o       (cm_rready),

    .m_awid_o         (cm_awid),
    .m_awaddr_o       (cm_awaddr),
    .m_awlen_o        (cm_awlen),
    .m_awsize_o       (cm_awsize),
    .m_awburst_o      (cm_awburst),
    .m_awlock_o       (cm_awlock),
    .m_awcache_o      (cm_awcache),
    .m_awprot_o       (cm_awprot),
    .m_awbar_o        (cm_awbar),
    .m_awdomain_o     (cm_awdomain),
    .m_awsnoop_o      (cm_awsnoop),
    .m_awvalid_o      (cm_awvalid),
    .m_awready        (cm_awready),
    .m_wdata_o        (cm_wdata),
    .m_wstrb_o        (cm_wstrb),
    .m_wlast_o        (cm_wlast),
    .m_wvalid_o       (cm_wvalid),
    .m_wready         (cm_wready),
    .m_bid            (cm_bid),
    .m_bresp          (cm_bresp),
    .m_bvalid         (cm_bvalid),
    .m_bready_o       (cm_bready),

    .retire_valid_o   (core_pad_retire_valid),
    .retire_pc_o      (core_pad_retire_pc),
    .retire_inst_o    (core_pad_retire_inst),
    .retire_rd_o      (),
    .retire_wdata_o   (),
    .retire_priv_o    (),
    .instret_o        (core_instret_o),
    .mcause_o         (core_mcause_o),
    .halted_o         (core_pad_halted),
    .pmu_evt_pulse_o  ()
  );

  // 中断直连：irq_o[6*c+k]，k 序 me/ms/mt/se/ss/st
  for (genvar g_irq = 0; g_irq < N_CORES; g_irq++) begin : g_irq_map
    assign core_me_int[g_irq] = pic_irq[6*g_irq + 0];
    assign core_ms_int[g_irq] = pic_irq[6*g_irq + 1];
    assign core_mt_int[g_irq] = pic_irq[6*g_irq + 2];
    assign core_se_int[g_irq] = pic_irq[6*g_irq + 3];
    assign core_ss_int[g_irq] = pic_irq[6*g_irq + 4];
    assign core_st_int[g_irq] = pic_irq[6*g_irq + 5];
  end

  // ===========================================================================
  // 数据面：分路 + 合并 + PIC
  // ===========================================================================
  openpif_soc_fabric #(
    .N_CORES       (N_CORES),
    .N_SRC         (N_SRC),
    .PLIC_BASE     (PLIC_BASE),
    .CLINT_BASE    (CLINT_BASE),
    .PLIC_SIZE     (PLIC_SIZE),
    .CLINT_SIZE    (CLINT_SIZE),
    .IOPMP_EN      (IOPMP_EN),
    .IOPMP_BASE    (IOPMP_BASE),
    .IOPMP_SRC_ID  (IOPMP_SRC_ID),
    .IOPMP_PLIC_SRC(IOPMP_PLIC_SRC),
    .ZONE_EN       (ZONE_EN),
    .TEE_CFG_BASE  (TEE_CFG_BASE),
    .TEE_EXT       (TEE_EXT)
  ) u_fabric (
    .clk (pll_cpu_clk),
    .rst_n (sys_fabric_rst_n),

    .c_arid (cm_arid), .c_araddr (cm_araddr), .c_arlen (cm_arlen),
    .c_arsize (cm_arsize), .c_arburst (cm_arburst),
    .c_arlock (cm_arlock), .c_arcache (cm_arcache),
    .c_arprot (cm_arprot), .c_ardomain (cm_ardomain),
    .c_arsnoop (cm_arsnoop), .c_arvalid (cm_arvalid),
    .c_arready (cm_arready),
    .c_rid (cm_rid), .c_rdata (cm_rdata), .c_rresp (cm_rresp),
    .c_rlast (cm_rlast), .c_rvalid (cm_rvalid), .c_rready (cm_rready),

    .c_awid (cm_awid), .c_awaddr (cm_awaddr), .c_awlen (cm_awlen),
    .c_awsize (cm_awsize), .c_awburst (cm_awburst),
    .c_awlock (cm_awlock), .c_awcache (cm_awcache),
    .c_awprot (cm_awprot), .c_awbar (cm_awbar),
    .c_awdomain (cm_awdomain), .c_awsnoop (cm_awsnoop),
    .c_awvalid (cm_awvalid), .c_awready (cm_awready),
    .c_wdata (cm_wdata), .c_wstrb (cm_wstrb), .c_wlast (cm_wlast),
    .c_wvalid (cm_wvalid), .c_wready (cm_wready),
    .c_bid (cm_bid), .c_bresp (cm_bresp), .c_bvalid (cm_bvalid),
    .c_bready (cm_bready),

    .irq_src_i (irq_src_i),
    .irq_src_pulse_i (irq_src_pulse_i),
    .sys_cnt_i (pad_cpu_sys_cnt),
    .irq_o (pic_irq),
    .par_violation_o (par_violation),
    .tee_viol_o (tee_viol),
    .iopmp_irq_o (iopmp_irq),

    // Zone 属性源 / 调试口指示 / TEE 安全使能
    .c_zoneid (core_pad_zoneid),
    .c_dbg (core_pad_halted),
    .mdbgen_i (pad_cpu_mdbgen),
    .zdbgen_i (pad_cpu_zdbgen),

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
  // JTAG / DM pad（手册 §13.1/§13.3）
  //   TDO 来自 cluster 内 DTM（DEBUG_EN=0 时 cluster 送 0）；
  //   ndmreset/hartreset 来自 cluster 内 DM（DEBUG_EN=0 时保持无效电平）。
  // ===========================================================================
  assign pad_tdt_dtm_tdo         = dbg_tdo;
  assign pad_tdt_dtm_tdo_en      = DEBUG_EN;
  assign tdt_dm_pad_ndmreset_n   = ~dbg_ndmreset;
  assign tdt_dm_pad_hartreset_n  = dbg_hartreset_n;

  // 显式消费本波不实现的 pad 输入（tie 表见文件头）
  logic unused_pads;
  assign unused_pads = &{1'b0,
                         pad_yy_scan_enable,
                         pad_yy_icg_scan_en,
                         pad_yy_dft_clk_rst_b,
                         pad_yy_dft_clk_disable,
                         pad_yy_dft_ram_hold,
                         pad_yy_dft_mcp_hold,
                         pad_yy_dft_clk_sel,
                         pad_yy_mbist_mode,
                         pad_yy_mbist_req,
                         pad_yy_mbist_rst_b,
                         pad_tdt_icg_scan_en,
                         // DEBUG_EN=0 时 cluster 不消费 JTAG 输入，在此显式吸收。
                         (DEBUG_EN ? 1'b0 : pad_tdt_dtm_tclk),
                         (DEBUG_EN ? 1'b0 : pad_tdt_dtm_trst_b),
                         (DEBUG_EN ? 1'b0 : pad_tdt_dtm_tms),
                         (DEBUG_EN ? 1'b0 : pad_tdt_dtm_tdi),
                         pad_core_hartid,
                         // 安全侧观测：Zone 属性与 IOPMP 中断本波无 SoC 引脚，
                         // 由 PIC 源/互连侧消费（此处显式吸收，防 lint 噪声）。
                         m_arzoneid, m_awzoneid, iopmp_irq};

  // ===========================================================================
  // SIM 不变式：hartid strap 必须等于 HART_BASE+x（cluster 由参数推导 hartid）
  // ===========================================================================
`ifndef SYNTHESIS
  for (genvar g_chk = 0; g_chk < N_CORES; g_chk++) begin : g_strap_chk
    assert property (@(posedge pll_cpu_clk) disable iff (!pad_cpu_rst_b)
        (pad_core_hartid[g_chk] == 8'(HART_BASE + g_chk)))
      else $error("soc: pad_core_hartid[%0d] must equal HART_BASE+x", g_chk);

    assert property (@(posedge pll_cpu_clk) disable iff (!pad_cpu_rst_b)
        (pad_core_rvba[g_chk][0] == 1'b0))
      else $error("soc: pad_core_rvba[%0d][0] must be 0", g_chk);
  end
`endif

endmodule
