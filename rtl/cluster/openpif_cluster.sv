// openpif_cluster.sv — 单 cluster 多 hart 集成顶层（SI-A1 + SI-A4 / W1）
//
// 职责（只做集成，不含指令语义）
//   1) 例化 N_CORES 个 `openpif_core_top`，共用单一时钟（`pll_cpu_clk` 同域）。
//   2) 每核 strap：`pad_core(x)_hartid`（本 W1 由 `HART_BASE + x` 推导）、
//      `pad_core(x)_rvba`（复位向量脚）、`pad_core(x)_rst_b`（独立复位）。
//   3) 复位顺序：`pad_cpu_rst_b` 先 2 级同步释放，各核 `pad_core(x)_rst_b`
//      再各自 2 级同步释放（异步置位、同步释放）；全局未释放时任何核不得释放。
//   4) 中断聚合：每核 6 路 `me/ms/mt/se/ss/st_int` → `irq_src_i` 的 mip 位
//      （1/3/5/7/9/11，见 spec/ip/interrupt_bus.md）；MCIP 保留透传到
//      mip[16]，LCOFI(13) 本波无源，tie 0。
//   5) AXI 主口：每核主口原样引出（多核一致性总线/共享 L2 属 M4，不在本单）。
//
// 手册口径（IM-R2S1）
//   §4.2 p34–36 单/双 cluster；§4.6 p45 `hartid[7:0]`；§5.5.1/5.5.2 p54–56
//   多核启动/复位顺序；§5.5.3 p56 rvba 可配。`pad_core(x)_rvba[39:0]` 的 bit0
//   必须为 0（复位 PC = rvba，见 spec/design/microarch/system.md §10）。
//
// 说明
//   · `rtl/common/` 目前没有通用复位同步器（`openpif_rst_sync` 未落地），本文件
//     内联 2 级同步链并在此注明；若后续 common 提供，替换为实例即可。
//   · 调试子系统在**本层**例化（`openpif_dbg_top` = DTM/TAP → DMI → DM），每核的
//     25 个 debug hook 直接接到它：hart0 是 DM 的选中 hart（抽象寄存器/PB/状态回灌），
//     hart0..DBG_HARTS-1 一起接受 halt/resume/reset-halt 广播，其余 hart hook tie 0。
//     `DEBUG_EN=0` 时整块不例化，JTAG 输入不消费、TDO/ndmreset/hartreset 保持无效电平。
//   · 单核用法：`N_CORES=1`、`pad_core_rvba[0]=0` 时 `boot_pc_i` 为 0，核内回落
//     `BOOT_PC_DFLT`（缺省 RESET_VEC），与直接例化 `openpif_core_top` 等价。
//
// @spec-ref spec/design/microarch/system.md §10（复位向量）
// @spec-ref spec/ip/interrupt_bus.md §2（mip 位号）
// @spec-ref spec/design/microarch/l2_bus.md §9（AXI/ACE-lite 主口）

module openpif_cluster
  import openpif_params_pkg::*;
#(
    // hart 数：1~4（手册 §1.1）。默认 1，保证单核集成即旧行为。
    parameter int unsigned N_CORES   = 1,
    // 本 cluster 的起始全局 hart 号：mhartid = HART_BASE + 核内序号。
    parameter int unsigned HART_BASE = 0,
    // 低功耗 pad 层（SI-B5/B6）总开关：0（默认）= lpmd/no_op/flush 恒为
    // 既有常量（端口加而不用，行为逐位不变）；1 = 由核侧状态驱动。
    parameter bit LPM_EN = 1'b0,
    // TEE pad 层（SI-B7）总开关：0（默认）= 安全调试全放行（mdbgen=1、
    // zdbgen=全 1），zoneid/par_violation 恒 0；1 = 由 pad 控制。
    parameter bit TEE_EN = 1'b0,
    // 调试子系统（RISC-V External Debug 0.13.2）总开关：
    //   1（默认）= 例化 `openpif_dbg_top`（DTM/TAP + DMI CDC + DM），每核 hook 接上；
    //   0        = 整块不例化：JTAG 输入不消费、`jtag_tdo_o`=0、
    //              `dm_ndmreset_o`=0、`dm_hartreset_n_o`=全 1，核侧 hook 全 tie 0
    //              —— 与未集成调试前的层次逐位等价。
    parameter bit DEBUG_EN = 1'b1,
    // 加入调试组的 hart 数（必须在 [1, N_CORES]，缺省 1 = 单 hart 拓扑）：
    //   · hart0 是 DM 的**选中 hart**（hasel=0 / hartsel=0，0.13.2 单 hart DM）：
    //     抽象寄存器访问、PB/ITR 注入、`dmstatus` 状态回灌（halted/dpc/dcsr.prv/
    //     step/cause）只走 hart0；
    //   · hart0..DBG_HARTS-1 一起接受 DM 的 halt / resume / reset-halt 广播与
    //     `dmcontrol.hartreset`（同步停机组）；`dcsr.step` 是 hart 私有位，只回 hart0；
    //   · hart >= DBG_HARTS 的 hook 全部 tie 0（不在调试域内）。
    parameter int unsigned DBG_HARTS = 1
) (
    // ---- 时钟 / 复位 -------------------------------------------------------
    // 单 cluster 单时钟：核 CPU 域与核内 SYS 域同源（核内 bus_cdc 退化为 1:1）。
    input  logic                              clk_i,
    // 全局复位：低有效、异步置位；内部 2 级同步释放后才允许各核释放。
    input  logic                              pad_cpu_rst_b,
    // 每核独立复位：低有效、异步置位（手册 pad_core(x)_rst_b）。
    input  logic [N_CORES-1:0]                pad_core_rst_b,

    // ---- 每核 strap --------------------------------------------------------
    // pad_core(x)_rvba[39:0]：复位启动地址，bit0 必须为 0。
    input  logic [N_CORES-1:0][39:0]          pad_core_rvba,
    // 本 W1 的 hart id 由 HART_BASE + x 推导；该输出供 SoC/DFT 观测/对齐 pad。
    output logic [N_CORES-1:0][HART_ID_W-1:0] core_hartid_o,
    // 同步后的每核复位（观测；低有效）。
    output logic [N_CORES-1:0]                core_rst_n_o,

    // ---- 低功耗 pad（集 表 4.9 p46；SI-B5/B6）------------------------------
    // 每核低功耗状态：00=低功耗（WFI），11=normal。
    output logic [N_CORES-1:0][1:0]           core_pad_lpmd_b,
    // L2 空闲：全核低功耗且各核 L2 无在飞。
    output logic                              cpu_pad_no_op,
    // L2 flush 四相握手（电平 req → done）。
    input  logic                              pad_cpu_l2cache_flush_req,
    output logic                              cpu_pad_l2cache_flush_done,
    // L2 上电 INIT 旁路（集 §4.3 p37 / §9.1 p74）。
    input  logic                              pad_cpu_l2cache_init_disable,
    // Core isolation（CPU 内无逻辑，SoC 预留）。
    input  logic [N_CORES-1:0]                pad_core_iso_en,

    // ---- TEE pad（集 表 4.10 p46；SI-B7）-----------------------------------
    input  logic                              pad_cpu_mdbgen,
    input  logic [15:0]                       pad_cpu_zdbgen,
    output logic [N_CORES-1:0][3:0]           core_pad_zoneid,
    output logic [N_CORES-1:0][4:0]           core_pad_par_violation,

    // ---- JTAG / 调试 pad（手册 §13.1；`DEBUG_EN=0` 时输入不消费）----------
    // 5 线 JTAG：TCK/TRST_N/TMS/TDI 进、TDO 出；TDO 的输出使能在 SoC pad 层
    // 由 `DEBUG_EN` 常量驱动（TDO 是专用调试脚，不与其他功能复用）。
    input  logic                              jtag_tclk_i,
    input  logic                              jtag_trst_n_i,
    input  logic                              jtag_tms_i,
    input  logic                              jtag_tdi_i,
    output logic                              jtag_tdo_o,
    // ---- DM 复位控制（手册 §13.3；对应 `tdt_dm_pad_*`）--------------------
    // `dm_ndmreset_o`：高有效 = `dmcontrol.ndmreset`（复位除 DM 外的整个系统）。
    // `dm_hartreset_n_o`：低有效 = `~dmcontrol.hartreset`，逐核（只对调试组有效）。
    output logic                              dm_ndmreset_o,
    output logic [N_CORES-1:0]                dm_hartreset_n_o,

    // ---- 中断 / 计时（ASYNC 域输入；同步器在 PIC/TB 侧，本波只做位映射）----
    input  logic [N_CORES-1:0]                pad_core_me_int,
    input  logic [N_CORES-1:0]                pad_core_ms_int,
    input  logic [N_CORES-1:0]                pad_core_mt_int,
    input  logic [N_CORES-1:0]                pad_core_se_int,
    input  logic [N_CORES-1:0]                pad_core_ss_int,
    input  logic [N_CORES-1:0]                pad_core_st_int,
    // MCIP（mip[16]）保留透传；无源时由集成方 tie 0。
    input  logic [N_CORES-1:0]                pad_core_mcip,
    input  logic [63:0]                       mtime_i,

    // ---- 每核 AXI/ACE-lite 主口（SYS 域）-----------------------------------
    output logic [N_CORES-1:0][BUS_ID_W-1:0]  m_arid_o,
    output logic [N_CORES-1:0][PA_W-1:0]      m_araddr_o,
    output logic [N_CORES-1:0][7:0]           m_arlen_o,
    output logic [N_CORES-1:0][2:0]           m_arsize_o,
    output logic [N_CORES-1:0][1:0]           m_arburst_o,
    output logic [N_CORES-1:0]                m_arlock_o,
    output logic [N_CORES-1:0][3:0]           m_arcache_o,
    output logic [N_CORES-1:0][2:0]           m_arprot_o,
    output logic [N_CORES-1:0][1:0]           m_ardomain_o,
    output logic [N_CORES-1:0][3:0]           m_arsnoop_o,
    output logic [N_CORES-1:0]                m_arvalid_o,
    input  logic [N_CORES-1:0]                m_arready,
    input  logic [N_CORES-1:0][BUS_ID_W-1:0]  m_rid,
    input  logic [N_CORES-1:0][127:0]         m_rdata,
    input  logic [N_CORES-1:0][3:0]           m_rresp,
    input  logic [N_CORES-1:0]                m_rlast,
    input  logic [N_CORES-1:0]                m_rvalid,
    output logic [N_CORES-1:0]                m_rready_o,

    output logic [N_CORES-1:0][BUS_ID_W-1:0]  m_awid_o,
    output logic [N_CORES-1:0][PA_W-1:0]      m_awaddr_o,
    output logic [N_CORES-1:0][7:0]           m_awlen_o,
    output logic [N_CORES-1:0][2:0]           m_awsize_o,
    output logic [N_CORES-1:0][1:0]           m_awburst_o,
    output logic [N_CORES-1:0]                m_awlock_o,
    output logic [N_CORES-1:0][3:0]           m_awcache_o,
    output logic [N_CORES-1:0][2:0]           m_awprot_o,
    output logic [N_CORES-1:0][2:0]           m_awbar_o,
    output logic [N_CORES-1:0][1:0]           m_awdomain_o,
    output logic [N_CORES-1:0][3:0]           m_awsnoop_o,
    output logic [N_CORES-1:0]                m_awvalid_o,
    input  logic [N_CORES-1:0]                m_awready,
    output logic [N_CORES-1:0][127:0]         m_wdata_o,
    output logic [N_CORES-1:0][15:0]          m_wstrb_o,
    output logic [N_CORES-1:0]                m_wlast_o,
    output logic [N_CORES-1:0]                m_wvalid_o,
    input  logic [N_CORES-1:0]                m_wready,
    input  logic [N_CORES-1:0][BUS_ID_W-1:0]  m_bid,
    input  logic [N_CORES-1:0][1:0]           m_bresp,
    input  logic [N_CORES-1:0]                m_bvalid,
    output logic [N_CORES-1:0]                m_bready_o,

    // ---- 退休 trace / 状态（观测，按核展开）--------------------------------
    output logic [N_CORES-1:0][5:0]           retire_valid_o,
    output logic [N_CORES-1:0][5:0][VA_W-1:0] retire_pc_o,
    output logic [N_CORES-1:0][5:0][31:0]     retire_inst_o,
    output logic [N_CORES-1:0][5:0][4:0]      retire_rd_o,
    output logic [N_CORES-1:0][5:0][63:0]     retire_wdata_o,
    output logic [N_CORES-1:0][1:0]           retire_priv_o,
    output logic [N_CORES-1:0][63:0]          instret_o,
    output logic [N_CORES-1:0][63:0]          mcause_o,
    output logic [N_CORES-1:0]                halted_o,
    output logic [N_CORES-1:0][63:0]          pmu_evt_pulse_o
);

  // =========================================================================
  // 调试子系统（DEBUG_EN）：JTAG(5 线) → DTM/TAP → DMI CDC → DM → 每核 hook
  //   · `openpif_dbg_top` 的 DM 挂 `pad_cpu_rst_b`（异步、低有效），**不**被
  //     `dmcontrol.ndmreset` 复位（0.13.2：ndmreset 复位除 DM 外的系统）。
  //   · hart0 = DM 的选中 hart：抽象寄存器访问 / PB-ITR 注入 / 状态回灌全走它。
  //   · halt / resume / reset-halt / hartreset 向 hart0..DBG_HARTS-1 广播（停机组）；
  //     `dcsr.step` 是 hart 私有位，只回 hart0；hart >= DBG_HARTS 全部 tie 0。
  // =========================================================================
  localparam int unsigned DBG_H = (DBG_HARTS < 1) ? 1
                                 : ((DBG_HARTS > N_CORES) ? N_CORES : DBG_HARTS);

  // DM → hart（单份；fan-out 见 g_dbg_fan）
  logic        dbg_halt_req;
  logic        dbg_resume_req;
  logic        dbg_step;
  logic        dbg_resethaltreq;
  logic        dbg_ndmreset;
  logic        dbg_hartreset;
  logic        dbg_reg_vld;
  logic        dbg_reg_wr;
  logic        dbg_reg_is_csr;
  logic [15:0] dbg_reg_addr;
  logic [63:0] dbg_reg_wdata;
  logic [1:0]  dbg_reg_size;
  logic        dbg_pb_vld;
  logic [31:0] dbg_pb_insn;
  logic        dbg_pb_itr;
  logic [N_CORES-1:0] dm_hartreset_n;   // ~dmcontrol.hartreset（逐核，低有效）

  // 每核 hook（下标 = 核内序号）
  logic [N_CORES-1:0]        dbg_halt_req_v;      // dbg_halt_req_i
  logic [N_CORES-1:0]        dbg_resume_req_v;    // dbg_resume_req_i
  logic [N_CORES-1:0]        dbg_resethaltreq_v;  // dbg_resethaltreq_i
  logic [N_CORES-1:0]        dbg_step_v;          // dbg_step_i
  logic [N_CORES-1:0]        dbg_wake_v;          // core_top.dbg_req_i（WFI 唤醒）
  logic [N_CORES-1:0]        dbg_halt_stub_v;     // core_top.dbg_halt_i（旧桩副本）
  logic [N_CORES-1:0]        dbg_reg_vld_v;
  logic [N_CORES-1:0]        dbg_reg_wr_v;
  logic [N_CORES-1:0]        dbg_reg_is_csr_v;
  logic [N_CORES-1:0][15:0]  dbg_reg_addr_v;
  logic [N_CORES-1:0][63:0]  dbg_reg_wdata_v;
  logic [N_CORES-1:0][1:0]   dbg_reg_size_v;
  logic [N_CORES-1:0]        dbg_pb_vld_v;
  logic [N_CORES-1:0][31:0]  dbg_pb_insn_v;
  logic [N_CORES-1:0]        dbg_pb_itr_v;
  // 核 → DM（只有 hart0 的接进 DM；其余保留显式信号，便于将来多 DM）
  logic [N_CORES-1:0]        core_dbg_halted;
  logic [N_CORES-1:0]        core_dbg_mode;
  logic [N_CORES-1:0][3:0]   core_dbg_cause;
  logic [N_CORES-1:0][63:0]  core_dbg_dpc;
  logic [N_CORES-1:0][1:0]   core_dbg_prv;
  logic [N_CORES-1:0]        core_dbg_step;
  logic [N_CORES-1:0]        core_dbg_reg_rsp_vld;
  logic [N_CORES-1:0]        core_dbg_reg_err;
  logic [N_CORES-1:0][63:0]  core_dbg_reg_rdata;
  logic [N_CORES-1:0][3:0]   core_dbg_pb_idx;
  logic [N_CORES-1:0]        core_dbg_pb_done;
  logic [N_CORES-1:0]        core_dbg_pb_err;

  for (genvar g_dbg_fan = 0; g_dbg_fan < N_CORES; g_dbg_fan++) begin : g_dbg_map
    // 停机组：hart < DBG_H 接受 halt/resume/reset-halt；其余不接。
    assign dbg_halt_req_v[g_dbg_fan]     = (g_dbg_fan < DBG_H) ? dbg_halt_req     : 1'b0;
    assign dbg_resume_req_v[g_dbg_fan]   = (g_dbg_fan < DBG_H) ? dbg_resume_req   : 1'b0;
    assign dbg_resethaltreq_v[g_dbg_fan] = (g_dbg_fan < DBG_H) ? dbg_resethaltreq : 1'b0;
    // WFI 唤醒源：halt/resume 请求都算（与 dbg_top 的 o_core_dbg_req 同口径）。
    assign dbg_wake_v[g_dbg_fan]         = dbg_halt_req_v[g_dbg_fan] |
                                           dbg_resume_req_v[g_dbg_fan];
    assign dbg_halt_stub_v[g_dbg_fan]    = dbg_halt_req_v[g_dbg_fan];
    // dcsr.step：DM 的 o_hart_step 是"hart0 dcsr.step 的回环"，只回 hart0。
    assign dbg_step_v[g_dbg_fan]         = (g_dbg_fan == 0) ? dbg_step : 1'b0;
    // 抽象寄存器访问 / PB-ITR 注入：只对选中 hart（hart0）。
    assign dbg_reg_vld_v[g_dbg_fan]      = (g_dbg_fan == 0) ? dbg_reg_vld    : 1'b0;
    assign dbg_reg_wr_v[g_dbg_fan]       = (g_dbg_fan == 0) ? dbg_reg_wr     : 1'b0;
    assign dbg_reg_is_csr_v[g_dbg_fan]   = (g_dbg_fan == 0) ? dbg_reg_is_csr : 1'b0;
    assign dbg_reg_addr_v[g_dbg_fan]     = (g_dbg_fan == 0) ? dbg_reg_addr   : 16'd0;
    assign dbg_reg_wdata_v[g_dbg_fan]    = (g_dbg_fan == 0) ? dbg_reg_wdata  : 64'd0;
    assign dbg_reg_size_v[g_dbg_fan]     = (g_dbg_fan == 0) ? dbg_reg_size   : 2'd0;
    assign dbg_pb_vld_v[g_dbg_fan]       = (g_dbg_fan == 0) ? dbg_pb_vld     : 1'b0;
    assign dbg_pb_insn_v[g_dbg_fan]      = (g_dbg_fan == 0) ? dbg_pb_insn    : 32'd0;
    assign dbg_pb_itr_v[g_dbg_fan]       = (g_dbg_fan == 0) ? dbg_pb_itr     : 1'b0;
    // dmcontrol.hartreset：只对调试组生效，其余核的 pad 输出保持"不复位"。
    assign dm_hartreset_n[g_dbg_fan]     = (g_dbg_fan < DBG_H) ? ~dbg_hartreset : 1'b1;
  end

  generate
    if (DEBUG_EN) begin : g_dbg
      openpif_dbg_top #(
          .IDCODE     (32'h1C92_06DB),
          .SEC_DBG_EN (1'b1),
          .USE_SYSAPB (1'b0),
          .DMI_APB_EN (1'b0)
      ) u_dbg_top (
          .tclk                (jtag_tclk_i),
          // TAP 复位 = JTAG TRST **并** 芯片 POR：只接 TRST 时，若集成方把 TRST 常 1
          // 又不给 TCK（例：不跑调试的用例/FPGA 顶层），TAP 触发器在 4 态仿真里会停在
          // X 并把 X 灌进 DMI；并入 POR 后上电即处于 Test-Logic-Reset（IEEE 1149.1
          // 允许 TRST 或上电复位把 TAP 带入 TLR）。
          .trst_n              (jtag_trst_n_i & pad_cpu_rst_b),
          .tms                 (jtag_tms_i),
          .tdi                 (jtag_tdi_i),
          .tdo                 (jtag_tdo_o),
          // DM 域：只受 pad 复位（不被 ndmreset 复位）。
          .clk                 (clk_i),
          .rst_n               (pad_cpu_rst_b),
          // USE_SYSAPB=0：APB 时钟/复位不参与逻辑，tie 到同一域保持环境一致。
          .sys_apb_clk_i       (clk_i),
          .sys_apb_rst_n_i     (pad_cpu_rst_b),
          // DMI_APB_EN=0：APB Master 端口恒 0、输入不消费（片内 DM 直收 DMI）。
          .dmi_psel            (),
          .dmi_penable         (),
          .dmi_pwrite          (),
          .dmi_paddr           (),
          .dmi_pwdata          (),
          .dmi_pready          ('0),
          .dmi_pslverr         ('0),
          .dmi_prdata          ('0),
          .o_hart_halt_req     (dbg_halt_req),
          .o_hart_resume_req   (dbg_resume_req),
          .o_hart_step         (dbg_step),
          .o_hart_resethaltreq (dbg_resethaltreq),
          .o_ndmreset          (dbg_ndmreset),
          .o_hartreset         (dbg_hartreset),
          .o_hart_reg_vld      (dbg_reg_vld),
          .o_hart_reg_wr       (dbg_reg_wr),
          .o_hart_reg_is_csr   (dbg_reg_is_csr),
          .o_hart_reg_addr     (dbg_reg_addr),
          .o_hart_reg_wdata    (dbg_reg_wdata),
          .o_hart_reg_size     (dbg_reg_size),
          .i_hart_reg_rsp_vld  (core_dbg_reg_rsp_vld[0]),
          .i_hart_reg_err      (core_dbg_reg_err[0]),
          .i_hart_reg_rdata    (core_dbg_reg_rdata[0]),
          .o_hart_pb_vld       (dbg_pb_vld),
          .o_hart_pb_insn      (dbg_pb_insn),
          .o_hart_pb_itr       (dbg_pb_itr),
          .i_hart_pb_idx       (core_dbg_pb_idx[0]),
          .i_hart_pb_done      (core_dbg_pb_done[0]),
          .i_hart_pb_err       (core_dbg_pb_err[0]),
          .i_hart_halted       (core_dbg_halted[0]),
          .i_hart_dbg_mode     (core_dbg_mode[0]),
          .i_hart_halt_cause   (core_dbg_cause[0]),
          .i_hart_dpc          (core_dbg_dpc[0]),
          .i_hart_dcsr_prv     (core_dbg_prv[0]),
          .i_hart_dcsr_step    (core_dbg_step[0]),
          .o_core_dbg_req      (),
          .o_core_dbg_halt     (),
          .o_core_dbg_resume   (),
          .o_hart_halt_cause   (),
          .o_hart_dpc          (),
          .o_hart_prv          (),
          .o_hart_unmatched    ()
      );
    end else begin : g_no_dbg
      // 未集成调试：JTAG 输入不消费、输出保持无效电平、hook 全 tie 0。
      assign jtag_tdo_o       = 1'b0;
      assign dbg_halt_req     = 1'b0;
      assign dbg_resume_req   = 1'b0;
      assign dbg_step         = 1'b0;
      assign dbg_resethaltreq = 1'b0;
      assign dbg_ndmreset     = 1'b0;
      assign dbg_hartreset    = 1'b0;
      assign dbg_reg_vld      = 1'b0;
      assign dbg_reg_wr       = 1'b0;
      assign dbg_reg_is_csr   = 1'b0;
      assign dbg_reg_addr     = 16'd0;
      assign dbg_reg_wdata    = 64'd0;
      assign dbg_reg_size     = 2'd0;
      assign dbg_pb_vld       = 1'b0;
      assign dbg_pb_insn      = 32'd0;
      assign dbg_pb_itr       = 1'b0;
    end
  endgenerate

  assign dm_ndmreset_o = dbg_ndmreset;

`ifndef SYNTHESIS
  // 参数越界在 Elab 阶段就炸，避免"静默截断到 N_CORES"掩盖集成错误。
  initial begin
    if (DBG_HARTS < 1 || DBG_HARTS > N_CORES)
      $fatal(1, "openpif_cluster: DBG_HARTS=%0d out of range [1, N_CORES=%0d]",
             DBG_HARTS, N_CORES);
  end
`endif

  // =========================================================================
  // 复位同步：全局 2 级 → 每核 2 级
  //   · 异步置位：任一 pad 低 ⇒ 立即清零（低有效）。
  //   · 同步释放：全局链稳定 2 拍后才允许各核链推进；各核再各自 2 拍。
  // =========================================================================
  logic [1:0]              cpu_rst_sync_q;
  logic [N_CORES-1:0]      core_rst_sync_q0;   // 每核同步链第 1 级
  logic [N_CORES-1:0]      core_rst_sync_q1;   // 每核同步链第 2 级（= 核复位）
  logic [N_CORES-1:0]      core_rst_async_n;   // pad_cpu & pad_core（异步复位源）
  logic                    cpu_rst_n_sync;

  // ndmreset（DM `dmcontrol.ndmreset`）复位**除 DM 外**的整个系统：本层只把它叠加到
  // 各核的异步复位源；DM 自身挂在 `pad_cpu_rst_b` 上（见 g_dbg 例化），不受其影响。
  assign core_rst_async_n = {N_CORES{pad_cpu_rst_b & ~dbg_ndmreset}} & pad_core_rst_b
                            & dm_hartreset_n;
  assign cpu_rst_n_sync   = cpu_rst_sync_q[1];
  assign core_rst_n_o     = core_rst_sync_q1;
  assign dm_hartreset_n_o = dm_hartreset_n;

  always_ff @(posedge clk_i or negedge pad_cpu_rst_b) begin
    if (!pad_cpu_rst_b) cpu_rst_sync_q <= 2'b00;
    else                cpu_rst_sync_q <= {cpu_rst_sync_q[0], 1'b1};
  end

  for (genvar g_rst = 0; g_rst < N_CORES; g_rst++) begin : g_rst_sync
    always_ff @(posedge clk_i or negedge core_rst_async_n[g_rst]) begin
      if (!core_rst_async_n[g_rst]) begin
        core_rst_sync_q0[g_rst] <= 1'b0;
        core_rst_sync_q1[g_rst] <= 1'b0;
      end else if (cpu_rst_n_sync) begin
        core_rst_sync_q0[g_rst] <= 1'b1;
        core_rst_sync_q1[g_rst] <= core_rst_sync_q0[g_rst];
      end
    end
  end

  // =========================================================================
  // 每核 strap / 中断聚合
  // =========================================================================
  logic [N_CORES-1:0][HART_ID_W-1:0] core_hartid;
  logic [N_CORES-1:0][63:0]          core_boot_pc;
  logic [N_CORES-1:0][16:0]          core_irq_src;
  // retire trace 的核输出（先落内部网，再按 OBS_TRACE_EN 门控到 cluster 端口）
  logic [N_CORES-1:0][5:0]           core_retire_valid;
  logic [N_CORES-1:0][5:0][VA_W-1:0] core_retire_pc;
  logic [N_CORES-1:0][5:0][31:0]     core_retire_inst;
  logic [N_CORES-1:0][5:0][4:0]      core_retire_rd;
  logic [N_CORES-1:0][5:0][63:0]     core_retire_wdata;
  logic [N_CORES-1:0][1:0]           core_retire_priv;

  for (genvar g_strap = 0; g_strap < N_CORES; g_strap++) begin : g_strap_map
    // mhartid = HART_BASE + 核内序号（cluster-major 连续编号）。
    assign core_hartid[g_strap]  = HART_ID_W'(HART_BASE + g_strap);
    // 复位 PC = pad_core(x)_rvba（bit0 必须为 0；system.md §10）。
    // rvba[0]==0 由下面的 SVA 守护；为 0 时核内回落 BOOT_PC_DFLT。
    assign core_boot_pc[g_strap] = {{(64-40){1'b0}}, pad_core_rvba[g_strap]};
  end

  assign core_hartid_o = core_hartid;

  always_comb begin
    for (int h = 0; h < N_CORES; h++) begin
      core_irq_src[h]     = 17'd0;
      core_irq_src[h][1]  = pad_core_ss_int[h];   // SSIP
      core_irq_src[h][3]  = pad_core_ms_int[h];   // MSIP
      core_irq_src[h][5]  = pad_core_st_int[h];   // STIP
      core_irq_src[h][7]  = pad_core_mt_int[h];   // MTIP
      core_irq_src[h][9]  = pad_core_se_int[h];   // SEIP
      core_irq_src[h][11] = pad_core_me_int[h];   // MEIP
      core_irq_src[h][16] = pad_core_mcip[h];     // MCIP（保留透传）
      // bit13 LCOFI 本波无源（tie 0）；其余位保持 0。
    end
  end

  // =========================================================================
  // 低功耗 / TEE pad 层（SI-B5/B6/B7）
  //   `QY_CORE_PWR_TEE` 定义时（= core_top 已带 lpmd/flush/init/TEE 端口）
  //   接真实核侧信号；未定义时核侧全部 tie 常量，pad 层输出在 LPM_EN/TEE_EN=0
  //   下为既有常量（端口加而不用）。
  // =========================================================================
`ifdef QY_CORE_PWR_TEE
  logic [N_CORES-1:0][1:0] core_lpmd_b;
  logic [N_CORES-1:0]      core_l2_busy;
  logic [N_CORES-1:0]      core_flush_done;
  logic [N_CORES-1:0][3:0] core_zoneid;
  logic [N_CORES-1:0][4:0] core_par_violation;
  logic [N_CORES-1:0]      core_flush_req;
  logic [N_CORES-1:0]      core_init_disable;
  logic                    core_mdbgen;
  logic [15:0]             core_zdbgen;
`endif

  openpif_cluster_lpm_tee #(
      .N_CORES (N_CORES),
      .LPM_EN  (LPM_EN),
      .TEE_EN  (TEE_EN)
  ) u_lpm_tee (
      .clk_i                     (clk_i),
      .rst_n_i                   (cpu_rst_n_sync),
      .pad_flush_req_i           (pad_cpu_l2cache_flush_req),
      .pad_l2cache_init_disable_i(pad_cpu_l2cache_init_disable),
      .pad_iso_en_i              (pad_core_iso_en),
      .core_lpmd_o               (core_pad_lpmd_b),
      .no_op_o                   (cpu_pad_no_op),
      .flush_done_o              (cpu_pad_l2cache_flush_done),
      .core_lpmd_i               (`ifdef QY_CORE_PWR_TEE core_lpmd_b `else {N_CORES{2'b11}} `endif),
      .core_l2_busy_i            (`ifdef QY_CORE_PWR_TEE core_l2_busy `else {N_CORES{1'b1}} `endif),
      .core_flush_done_i         (`ifdef QY_CORE_PWR_TEE core_flush_done `else {N_CORES{1'b0}} `endif),
      .core_flush_req_o          (`ifdef QY_CORE_PWR_TEE core_flush_req `else `endif),
      .core_init_disable_o       (`ifdef QY_CORE_PWR_TEE core_init_disable `else `endif),
      .pad_mdbgen_i              (pad_cpu_mdbgen),
      .pad_zdbgen_i              (pad_cpu_zdbgen),
      .core_zoneid_o             (core_pad_zoneid),
      .core_par_violation_o      (core_pad_par_violation),
      .core_zoneid_i             (`ifdef QY_CORE_PWR_TEE core_zoneid `else '0 `endif),
      .core_par_violation_i      (`ifdef QY_CORE_PWR_TEE core_par_violation `else '0 `endif),
      // 全 cluster 篡改指示（手册表 4.10 的 OR）：本层不引出端口，SoC 侧用逐核
      // `core_pad_par_violation[N][4:0]` 自行 OR；此处悬空只为消 PINMISSING。
      .par_violation_o           (),
      .core_mdbgen_o             (`ifdef QY_CORE_PWR_TEE core_mdbgen `else `endif),
      .core_zdbgen_o             (`ifdef QY_CORE_PWR_TEE core_zdbgen `else `endif)
  );

  // =========================================================================
  // 核实例
  // =========================================================================
  for (genvar g_core_i = 0; g_core_i < N_CORES; g_core_i++) begin : g_core_inst
    openpif_core_top u_core (
        .clk_i             (clk_i),
        .sys_clk_i         (clk_i),              // 单 cluster 单时钟域
        .rst_n             (core_rst_n_o[g_core_i]),
        .boot_pc_i         (core_boot_pc[g_core_i]),
        .hartid_i          (core_hartid[g_core_i]),

        .irq_src_i         (core_irq_src[g_core_i]),
        .mtime_i           (mtime_i),
        .dbg_req_i         (dbg_wake_v[g_core_i]),
        .dbg_halt_i        (dbg_halt_stub_v[g_core_i]),

`ifdef QY_CORE_PWR_TEE
        // SI-B5/B6/B7 核侧端口（补丁落地后由 `QY_CORE_PWR_TEE` 打开）。
        .lpmd_b_o               (core_lpmd_b[g_core_i]),
        .l2_busy_o              (core_l2_busy[g_core_i]),
        .l2cache_flush_req_i    (core_flush_req[g_core_i]),
        .l2cache_flush_done_o   (core_flush_done[g_core_i]),
        .l2cache_init_disable_i (core_init_disable[g_core_i]),
        .mdbgen_i               (core_mdbgen),
        .zdbgen_i               (core_zdbgen),
        .zoneid_o               (core_zoneid[g_core_i]),
        .par_violation_o        (core_par_violation[g_core_i]),
`else
        // TEE pad 层未编译（无 `QY_CORE_PWR_TEE`）时的**必须**接法：按 TEE_EN=0 的
        // 缺省口径「安全调试全放行」tie mdbgen=1 / zdbgen=全 1。悬空（默认 0）会让
        // core_top 的 `dbg_sec_en = mdbgen | zdbgen[zoneid]` 恒 0，DM 的 halt/抽象
        // 访问/PB 全部被屏蔽 —— JTAG 能读到 DM 寄存器但永远停不住 hart。
        .mdbgen_i               (1'b1),
        .zdbgen_i               (16'hFFFF),
        .zoneid_o               (),
        .par_violation_o        (),
`endif

        // ---- 调试 hook（DEBUG_EN）：hart0 直连 DM，其余按 DBG_HARTS 广播/tie 0 ----
        .dbg_halt_req_i     (dbg_halt_req_v[g_core_i]),
        .dbg_resume_req_i   (dbg_resume_req_v[g_core_i]),
        .dbg_resethaltreq_i (dbg_resethaltreq_v[g_core_i]),
        .dbg_step_i         (dbg_step_v[g_core_i]),
        .dbg_reg_vld_i      (dbg_reg_vld_v[g_core_i]),
        .dbg_reg_wr_i       (dbg_reg_wr_v[g_core_i]),
        .dbg_reg_is_csr_i   (dbg_reg_is_csr_v[g_core_i]),
        .dbg_reg_addr_i     (dbg_reg_addr_v[g_core_i]),
        .dbg_reg_wdata_i    (dbg_reg_wdata_v[g_core_i]),
        .dbg_reg_size_i     (dbg_reg_size_v[g_core_i]),
        .dbg_reg_rsp_vld_o  (core_dbg_reg_rsp_vld[g_core_i]),
        .dbg_reg_err_o      (core_dbg_reg_err[g_core_i]),
        .dbg_reg_rdata_o    (core_dbg_reg_rdata[g_core_i]),
        .dbg_pb_vld_i       (dbg_pb_vld_v[g_core_i]),
        .dbg_pb_insn_i      (dbg_pb_insn_v[g_core_i]),
        .dbg_pb_itr_i       (dbg_pb_itr_v[g_core_i]),
        .dbg_pb_idx_o       (core_dbg_pb_idx[g_core_i]),
        .dbg_pb_done_o      (core_dbg_pb_done[g_core_i]),
        .dbg_pb_err_o       (core_dbg_pb_err[g_core_i]),
        .dbg_halted_o       (core_dbg_halted[g_core_i]),
        .dbg_mode_o         (core_dbg_mode[g_core_i]),
        .dbg_halt_cause_o   (core_dbg_cause[g_core_i]),
        .dbg_dpc_o          (core_dbg_dpc[g_core_i]),
        .dbg_dcsr_prv_o     (core_dbg_prv[g_core_i]),
        .dbg_dcsr_step_o    (core_dbg_step[g_core_i]),

        .m_arid            (m_arid_o[g_core_i]),
        .m_araddr          (m_araddr_o[g_core_i]),
        .m_arlen           (m_arlen_o[g_core_i]),
        .m_arsize          (m_arsize_o[g_core_i]),
        .m_arburst         (m_arburst_o[g_core_i]),
        .m_arlock          (m_arlock_o[g_core_i]),
        .m_arcache         (m_arcache_o[g_core_i]),
        .m_arprot          (m_arprot_o[g_core_i]),
        .m_ardomain        (m_ardomain_o[g_core_i]),
        .m_arsnoop         (m_arsnoop_o[g_core_i]),
        .m_arvalid         (m_arvalid_o[g_core_i]),
        .m_arready         (m_arready[g_core_i]),
        .m_rid             (m_rid[g_core_i]),
        .m_rdata           (m_rdata[g_core_i]),
        .m_rresp           (m_rresp[g_core_i]),
        .m_rlast           (m_rlast[g_core_i]),
        .m_rvalid          (m_rvalid[g_core_i]),
        .m_rready          (m_rready_o[g_core_i]),

        .m_awid            (m_awid_o[g_core_i]),
        .m_awaddr          (m_awaddr_o[g_core_i]),
        .m_awlen           (m_awlen_o[g_core_i]),
        .m_awsize          (m_awsize_o[g_core_i]),
        .m_awburst         (m_awburst_o[g_core_i]),
        .m_awlock          (m_awlock_o[g_core_i]),
        .m_awcache         (m_awcache_o[g_core_i]),
        .m_awprot          (m_awprot_o[g_core_i]),
        .m_awbar           (m_awbar_o[g_core_i]),
        .m_awdomain        (m_awdomain_o[g_core_i]),
        .m_awsnoop         (m_awsnoop_o[g_core_i]),
        .m_awvalid         (m_awvalid_o[g_core_i]),
        .m_awready         (m_awready[g_core_i]),
        .m_wdata           (m_wdata_o[g_core_i]),
        .m_wstrb           (m_wstrb_o[g_core_i]),
        .m_wlast           (m_wlast_o[g_core_i]),
        .m_wvalid          (m_wvalid_o[g_core_i]),
        .m_wready          (m_wready[g_core_i]),
        .m_bid             (m_bid[g_core_i]),
        .m_bresp           (m_bresp[g_core_i]),
        .m_bvalid          (m_bvalid[g_core_i]),
        .m_bready          (m_bready_o[g_core_i]),

        .retire_valid_o    (core_retire_valid[g_core_i]),
        .retire_pc_o       (core_retire_pc[g_core_i]),
        .retire_inst_o     (core_retire_inst[g_core_i]),
        .retire_rd_o       (core_retire_rd[g_core_i]),
        .retire_wdata_o    (core_retire_wdata[g_core_i]),
        .retire_priv_o     (core_retire_priv[g_core_i]),
        .instret_o         (instret_o[g_core_i]),
        .mcause_o          (mcause_o[g_core_i]),
        .halted_o          (halted_o[g_core_i]),
        .o_pmu_evt_pulse   (pmu_evt_pulse_o[g_core_i])
    );
  end

  // =========================================================================
  // retire trace 门控（REQ-OBS-01）
  //   OBS_TRACE_EN=1：原样引出（默认，逐位等价于加参数前）。
  //   OBS_TRACE_EN=0：trace 端口恒 0；核的 retire 输出在本层失去负载，
  //   综合据此裁掉 trace 汇聚/产生逻辑（省 LUT/FF）。状态观测
  //   （instret/mcause/halted）不受影响。
  //   用三元表达式而不是 generate-if：Elab 后常量折叠，两种配置都无未用网告警。
  // =========================================================================
  assign retire_valid_o = OBS_TRACE_EN ? core_retire_valid : '0;
  assign retire_pc_o    = OBS_TRACE_EN ? core_retire_pc    : '0;
  assign retire_inst_o  = OBS_TRACE_EN ? core_retire_inst  : '0;
  assign retire_rd_o    = OBS_TRACE_EN ? core_retire_rd    : '0;
  assign retire_wdata_o = OBS_TRACE_EN ? core_retire_wdata : '0;
  assign retire_priv_o  = OBS_TRACE_EN ? core_retire_priv  : '0;

  // =========================================================================
  // SIM 不变式（SVA；VCS 默认检查，Verilator 需 --assert）
  // =========================================================================
`ifndef SYNTHESIS
  // 复位/strap 在 SVA 里既作异步复位又作采样信号，Verilator 会报 SYNCASYNCNET；
  // 这是断言观测用法，不是真实的同步数据路径。
  /* verilator lint_off SYNCASYNCNET */
  // 首个时钟沿没有 $past 采样（$stable 会因 X/初值误报）；用一个计数器让
  // 稳定性断言从第 3 拍起算。仅仿真存在，综合不可见。
  int unsigned reset_strap_chk_cyc;
  always_ff @(posedge clk_i) reset_strap_chk_cyc <= reset_strap_chk_cyc + 1;
  for (genvar g_chk = 0; g_chk < N_CORES; g_chk++) begin : g_chk_sva
    // rvba 是静态 strap：默认只要求 bit0=0（复位 PC 2 B 对齐）；定义
    // `QY_BOOT_PC_4K` 时要求 4 KiB 页对齐（FPGA/BRAM 集成约束，REQ-BOOT-01）。
    assert property (@(posedge clk_i) disable iff (!pad_cpu_rst_b)
        (pad_core_rvba[g_chk][BOOT_PC_ALIGN_LSB-1:0] == '0))
      else $error("cluster: pad_core_rvba[%0d] low %0d bit(s) must be 0", g_chk,
                  BOOT_PC_ALIGN_LSB);

    // rvba 是静态 strap：任一复位有效期间不得变化（复位期间被稳定采样，
    // 对应 core_top → pc_gen 的 `pc_q <= boot_pc_i` 异步复位采样）。
    assert property (@(posedge clk_i)
        ((reset_strap_chk_cyc > 1) &&
         (!pad_cpu_rst_b || !pad_core_rst_b[g_chk]))
        |-> $stable(pad_core_rvba[g_chk]))
      else $error("cluster: pad_core_rvba[%0d] changed while reset asserted", g_chk);

    // 任一 pad 复位有效 ⇒ 该核复位不得释放（异步置位、低有效）。
    assert property (@(posedge clk_i)
        (core_rst_n_o[g_chk] |-> (pad_cpu_rst_b && pad_core_rst_b[g_chk])))
      else $error("cluster: core %0d reset released while a pad reset is low", g_chk);

    // 复位顺序：核复位释放前，全局同步链必须已释放（pad_cpu_rst_b 先行）。
    assert property (@(posedge clk_i)
        $rose(core_rst_n_o[g_chk]) |-> cpu_rst_n_sync)
      else $error("cluster: core %0d reset released before pad_cpu_rst_b sync", g_chk);

    // DM 复位控制：ndmreset（高有效）或 hartreset（逐核低有效）有效时该核不得释放。
    assert property (@(posedge clk_i)
        ((dbg_ndmreset || !dm_hartreset_n[g_chk]) |-> !core_rst_n_o[g_chk]))
      else $error("cluster: core %0d running while dm ndmreset/hartreset active", g_chk);
  end
  /* verilator lint_on SYNCASYNCNET */
`endif

endmodule
